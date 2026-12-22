// Patch M5 P5 job tests (docs/memory-import-m5/SPEC.md rev 2 §3.3-§3.5, §4.1; T6, T19 and the job rules):
// accept (memory off, cap, same bytes), job grouping (10 minutes, same origin), backoff and the 14-day `failed`,
// the fast hint, OCR digit normalisation, input order and sign-in pages, and how requests are split.

import XCTest

final class M5ImportJobTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_790_078_400)

    private func doc(_ sha: String, _ status: DocStatus, created: Date? = nil, lastAttempt: Date? = nil, attempts: Int = 0) -> MemoryDocument {
        MemoryDocument(id: UUID(), importOrigin: ImportOrigin.share, kind: .image, title: "Photo", kindGuess: nil, summary: nil,
                       createdAt: created ?? t0, updatedAt: created ?? t0, mime: nil, pageCount: nil, sha256: sha, thumbId: nil,
                       textPartIds: [], scheduleSetId: nil, factIds: [], status: status, statusLine: nil, attempts: attempts,
                       lastAttemptAt: lastAttempt, originalStored: true, url: nil)
    }

    private func job(_ items: [ImportJobItem], origin: String = ImportOrigin.share) -> ImportJob {
        ImportJob(id: UUID(), origin: origin, createdAt: t0, timezone: "Europe/London", items: items)
    }

    private func image() -> ImportJobItem { ImportJobItem(kind: .image, uti: "public.jpeg", data: Data([1, 2, 3])) }

    // MARK: Accept and T6

    func testMemoryOffNeverSaves() {
        XCTAssertEqual(ImportAcceptRules.gate(vaultReady: false, memoryPathIsVault: true, flagMemoryImport: true), .memoryOff)
        XCTAssertEqual(ImportAcceptRules.gate(vaultReady: true, memoryPathIsVault: false, flagMemoryImport: true), .memoryOff)
        XCTAssertEqual(ImportAcceptRules.gate(vaultReady: true, memoryPathIsVault: true, flagMemoryImport: false), .memoryOff)
        XCTAssertNil(ImportAcceptRules.gate(vaultReady: true, memoryPathIsVault: true, flagMemoryImport: true))
    }

    func testJobShapeAndDocumentCap() {
        XCTAssertEqual(ImportAcceptRules.validate(job(Array(repeating: image(), count: 11)), sizes: Array(repeating: 3, count: 11)), .tooMany)
        let pdf = ImportJobItem(kind: .pdf, uti: "com.adobe.pdf", data: Data([1]))
        XCTAssertEqual(ImportAcceptRules.validate(job([pdf]), sizes: [26 * 1024 * 1024]), .tooLarge)
        XCTAssertEqual(ImportAcceptRules.validate(job(Array(repeating: pdf, count: 4)), sizes: [1, 1, 1, 1]), .tooMany)
        XCTAssertEqual(ImportAcceptRules.validate(job([]), sizes: []), .unsupported)
        XCTAssertNil(ImportAcceptRules.validate(job(Array(repeating: image(), count: 10)), sizes: Array(repeating: 3, count: 10)))
        XCTAssertEqual(ImportAcceptRules.capRefusal(documentCount: 1_000, newRows: 1), .documentsFull)
        XCTAssertEqual(ImportAcceptRules.capRefusal(documentCount: 999, newRows: 2), .documentsFull)
        XCTAssertNil(ImportAcceptRules.capRefusal(documentCount: 999, newRows: 1))
        XCTAssertNil(ImportAcceptRules.capRefusal(documentCount: 1_000, newRows: 0))
    }

    func testT6SameBytesDoneIsAlreadySaved() {
        let done = doc("h", .done), partial = doc("p", .partial)
        XCTAssertEqual(ImportAcceptRules.decide(sha256: "h", existing: [done], now: t0), .alreadySaved(done.id))
        XCTAssertEqual(ImportAcceptRules.decide(sha256: "p", existing: [partial], now: t0), .alreadySaved(partial.id))
        XCTAssertEqual(ImportAcceptRules.decide(sha256: "new", existing: [done], now: t0), .new)
        XCTAssertEqual(ImportAcceptRules.combine(decisions: [.alreadySaved(done.id)], committed: []), .alreadySaved(documentId: done.id))
    }

    func testT6SameBytesAfterFailedOrStaleReadingIsReread() {
        let failed = doc("f", .failed), unreadable = doc("u", .unreadable)
        let stale = doc("s", .reading, lastAttempt: t0.addingTimeInterval(-601))
        let fresh = doc("r", .reading, lastAttempt: t0.addingTimeInterval(-60))
        XCTAssertEqual(ImportAcceptRules.decide(sha256: "f", existing: [failed], now: t0), .reread(failed.id))
        XCTAssertEqual(ImportAcceptRules.decide(sha256: "u", existing: [unreadable], now: t0), .reread(unreadable.id))
        XCTAssertEqual(ImportAcceptRules.decide(sha256: "s", existing: [stale], now: t0), .reread(stale.id))
        XCTAssertEqual(ImportAcceptRules.decide(sha256: "r", existing: [fresh], now: t0), .inProgress(fresh.id))
        XCTAssertEqual(ImportAcceptRules.combine(decisions: [.reread(failed.id)], committed: []), .rereading(documentId: failed.id))
        // `.accepted` (the "Saved" moment) only with a committed new row.
        let id = UUID()
        XCTAssertEqual(ImportAcceptRules.combine(decisions: [.new, .reread(failed.id)], committed: [id]), .accepted(documentIds: [id]))
        XCTAssertEqual(ImportAcceptRules.combine(decisions: [.new], committed: []), .refused(.failed))
    }

    func testHashing() {
        XCTAssertEqual(ImportHash.sha256Hex(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("m5-hash-\(UUID().uuidString)")
        try? Data("abc".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(ImportHash.sha256Hex(fileURL: url), ImportHash.sha256Hex(Data("abc".utf8)))
    }

    // MARK: Grouping

    func testSameOriginWithinTenMinutesJoins() {
        let group = ImportJobGroup(setId: UUID(), origin: ImportOrigin.share, lastJobAt: t0)
        XCTAssertEqual(ImportJobGrouping.join(origin: ImportOrigin.share, at: t0.addingTimeInterval(599), groups: [group])?.setId, group.setId)
        XCTAssertNil(ImportJobGrouping.join(origin: ImportOrigin.share, at: t0.addingTimeInterval(601), groups: [group]))
        XCTAssertNil(ImportJobGrouping.join(origin: ImportOrigin.photos, at: t0.addingTimeInterval(60), groups: [group]))
        XCTAssertTrue(ImportJobGrouping.prune([group], now: t0.addingTimeInterval(700)).isEmpty)
    }

    // MARK: Backoff and status

    func testBackoffLadderAndFourteenDayFailure() {
        XCTAssertEqual(ImportBackoff.delay(afterFailures: 1), 60)
        XCTAssertEqual(ImportBackoff.delay(afterFailures: 2), 300)
        XCTAssertEqual(ImportBackoff.delay(afterFailures: 3), 1_800)
        XCTAssertEqual(ImportBackoff.delay(afterFailures: 4), 21_600)
        XCTAssertEqual(ImportBackoff.delay(afterFailures: 9), 21_600)
        let d = doc("x", .reading, lastAttempt: t0, attempts: 2)
        XCTAssertFalse(ImportBackoff.isDue(d, now: t0.addingTimeInterval(299)))
        XCTAssertTrue(ImportBackoff.isDue(d, now: t0.addingTimeInterval(300)))
        XCTAssertTrue(ImportBackoff.isDue(doc("y", .reading), now: t0))
        let old = doc("z", .reading, created: t0.addingTimeInterval(-14 * 86_400), lastAttempt: t0, attempts: 30)
        XCTAssertTrue(ImportBackoff.hasGivenUp(old, now: t0))
        XCTAssertFalse(ImportBackoff.hasGivenUp(doc("w", .reading, attempts: 0), now: t0.addingTimeInterval(20 * 86_400)))
        XCTAssertEqual(ImportStatusLine.waitingForServer, "Waiting for Aster\u{2019}s server update")
        XCTAssertEqual(ImportStatusLine.waitingForServer, MemoryImportCopy.waitingForServer)
    }

    // MARK: Hint and OCR text

    func testFastHint() {
        XCTAssertTrue(ImportHint.isTimetable("Mon Tue Wed 9:00 10:00 11:00 12pm"))
        XCTAssertFalse(ImportHint.isTimetable("Mon Tue 9:00 10:00 11:00 12:00"))
        XCTAssertFalse(ImportHint.isTimetable("Monday Tuesday Wednesday 9:00 10:00"))
    }

    func testDigitNormalisationOnlyInsideRoomAndTimeTokens() {
        XCTAssertEqual(ImportOCRText.normaliseDigits("Room S2.O1 at 1O:3O"), "Room S2.01 at 10:30")
        XCTAssertEqual(ImportOCRText.normaliseDigits("Online lecture Oxford"), "Online lecture Oxford")
        XCTAssertEqual(ImportOCRText.normaliseDigits("Hall l.12"), "Hall 1.12")
    }

    // MARK: T19 input order and sign-in pages

    func testT19InputOrder() {
        let pdf = ImportJobItem(kind: .pdf, uti: "com.adobe.pdf", data: Data([1]))
        let img = image()
        let page = ImportJobItem(kind: .url, uti: "public.url", name: "Timetable", text: "Monday 9:00", url: "https://uni.example/tt")
        let link = ImportJobItem(kind: .url, uti: "public.url", url: "https://uni.example/tt")
        XCTAssertEqual(ImportInputOrder.primary([link, page, img, pdf]), .pdf(3))
        XCTAssertEqual(ImportInputOrder.primary([link, page, img]), .image(2))
        XCTAssertEqual(ImportInputOrder.primary([link, page]), .pageText(1))
        XCTAssertEqual(ImportInputOrder.primary([link]), .fetch(0))
        XCTAssertEqual(ImportInputOrder.primary([ImportJobItem(kind: .url, uti: "public.url", url: "http://uni.example/tt")]), .none)
        XCTAssertTrue(ImportInputOrder.isFetchable("webcal://uni.example/feed.ics"))
        XCTAssertFalse(ImportInputOrder.isFetchable("file:///etc/passwd"))
        XCTAssertEqual(ImportInputOrder.feedURL("webcal://uni.example/feed.ics")?.absoluteString, "https://uni.example/feed.ics")
        XCTAssertNil(ImportInputOrder.feedURL("http://uni.example/feed.ics"))
        XCTAssertTrue(ImportInputOrder.isFeed("https://uni.example/a.ics"))
    }

    func testT19LoginDetection() {
        XCTAssertTrue(ImportLoginDetector.needsSignIn(title: "Timetable", text: "Username\nPassword", hasPassword: true))
        XCTAssertTrue(ImportLoginDetector.needsSignIn(title: "Single Sign-On", text: "Continue with your university account", hasPassword: false))
        XCTAssertTrue(ImportLoginDetector.needsSignIn(title: nil, text: "Log in to MyUni\nEmail", hasPassword: false))
        XCTAssertFalse(ImportLoginDetector.needsSignIn(title: "My timetable", text: "Monday 09:00 Algorithms", hasPassword: false))
        // A real timetable page with a "Log in" link and lots of text is not a sign-in page.
        let long = Array(repeating: "Algorithms 09:00", count: 200).joined(separator: " ")
        XCTAssertFalse(ImportLoginDetector.needsSignIn(title: "Log in · Timetable", text: long, hasPassword: true))
    }

    // MARK: Crash fix (24 Oct): the page title is cut with the page's own positions

    /// The title's ends were counted in characters of `html.lowercased()` and used as positions in the page. "Ⓜ" (an
    /// emoji) + ZWJ + emoji is one character, but its lowercase "ⓜ" is not an emoji and the sequence splits in two, so a
    /// title of such sequences ran past the end of the page and trapped ("String index is out of bounds") when a shared
    /// link was fetched.
    func testPageTitleOfEmojiSequencesNeverTraps() {
        let many = String(repeating: "Ⓜ\u{200D}👍", count: 20)
        XCTAssertEqual(ImportWebText.pageText(Data(("<title>" + many + "</title>").utf8)).title, many)
    }

    /// One such sequence in a title pulled the "<" of "</title>" into it ("Ⓜ‍👍 News<").
    func testPageTitleWithAnEmojiSequenceIsExact() {
        let page = ImportWebText.pageText(Data("<title>Ⓜ\u{200D}👍 News</title><p>Body text here".utf8))
        XCTAssertEqual(page.title, "Ⓜ\u{200D}👍 News")
        XCTAssertEqual(page.text, "Ⓜ\u{200D}👍 News Body text here")
    }

    /// Ordinary pages give exactly the title, text and password flag they gave before the fix (these also pass on the old
    /// code): tags in capitals, an attribute on <title>, "İ" in the title, no title.
    func testPageTextOfOrdinaryPagesIsUnchanged() {
        let a = ImportWebText.pageText(Data(
            "<HTML><HEAD><TITLE>My Timetable &amp; Rooms</TITLE></HEAD><BODY><p>Monday 09:00 Algorithms</p></BODY></HTML>".utf8))
        XCTAssertEqual(a.title, "My Timetable & Rooms")
        XCTAssertEqual(a.text, "Monday 09:00 Algorithms")
        XCTAssertFalse(a.hasPassword)
        let b = ImportWebText.pageText(Data(
            "<html><head><title lang=\"en\">İstanbul office</title></head><body>Sign in<br><input type=PASSWORD></body></html>".utf8))
        XCTAssertEqual(b.title, "İstanbul office")
        XCTAssertEqual(b.text, "Sign in")
        XCTAssertTrue(b.hasPassword)
        let c = ImportWebText.pageText(Data("<html><body><p>No title here</p></body></html>".utf8))
        XCTAssertNil(c.title)
        XCTAssertEqual(c.text, "No title here")
        XCTAssertFalse(c.hasPassword)
    }

    // MARK: Requests (SPEC §4.1)

    func testRequestBatchesSplitOneJob() {
        let images = (0..<8).map { _ in ImportRequestPart.image(base64: String(repeating: "A", count: 400)) }
        let text = ImportRequestPart.textPart(String(repeating: "x", count: 50_000), title: "Page")
        let batches = ImportRequestBuilder.batches(images + [text])
        XCTAssertEqual(batches.map { $0.filter { $0.kind == .image }.count }, [6, 2])
        XCTAssertEqual(batches[0].filter { $0.kind == .text }.first?.text?.count, 40_000)
        let pdf = ImportRequestPart.pdf(base64: "QUJD", pages: 3)
        XCTAssertEqual(ImportRequestBuilder.batches([pdf, images[0]]).map(\.count), [1, 1])
        XCTAssertEqual(ImportRequestBuilder.batches([text]).count, 1)
        // A big image set splits by bytes too.
        let big = (0..<3).map { _ in ImportRequestPart.image(base64: String(repeating: "A", count: 3 * 1024 * 1024)) }
        XCTAssertEqual(ImportRequestBuilder.batches(big).count, 2)
        XCTAssertTrue(ImportRequestBuilder.pdfFitsAsOnePart(rawBytes: 5_900_000, pages: 20))
        XCTAssertFalse(ImportRequestBuilder.pdfFitsAsOnePart(rawBytes: 5_900_001, pages: 3))
        // Step 6: the largest one-part PDF's base64 leaves room under the 8 MiB body cap for 40,000 characters of
        // text (worst case 6 bytes each once JSON-escaped) and 60 notes of 300 characters.
        let base64 = (ImportRequestBuilder.pdfRawMaxBytes + 2) / 3 * 4
        XCTAssertLessThan(base64 + 40_000 * 6 + 60 * 300 * 6 + 16_384, ImportRequestBuilder.maxBodyBytes)
        XCTAssertFalse(ImportRequestBuilder.pdfFitsAsOnePart(rawBytes: 1_000, pages: 21))
    }

    func testRequestBodyAllowlist() {
        let context = ImportRequestContext(jobId: UUID(), origin: ImportOrigin.ical, timezone: "Europe/London", at: t0, hintTimetable: true,
                                           notes: ["note"])
        let body = ImportRequestBuilder.body(parts: [.image(base64: "QUJD")], context: context, scheduleWire: [])
        XCTAssertEqual(Set(body.keys), ["job", "origin", "timezone", "at", "parts", "hint", "notes", "schedules"])
        XCTAssertEqual(body["origin"]?.stringValue, ImportOrigin.files)   // `ical` is never sent
        XCTAssertEqual(body["hint"]?.stringValue, "timetable")
        XCTAssertEqual(body["at"]?.stringValue, "2026-09-22T13:00:00+01:00")
        XCTAssertEqual(body["parts"]?.arrayValue?.first?["data"]?.stringValue, "QUJD")
        XCTAssertNil(JSONValue.object(body).encodedString().range(of: "ocr"))
    }
}
