// Patch M5 P1 (docs/memory-import-m5 SPEC §3.1, T11): the share inbox format, commit, drain rules and the
// extension's source boundary. Hostless: temporary folders stand in for the App Group container.

import CryptoKit
import XCTest

final class M5InboxTests: XCTestCase {
    private var container: URL!
    private var key: P256.KeyAgreement.PrivateKey!

    override func setUpWithError() throws {
        container = FileManager.default.temporaryDirectory.appendingPathComponent("m5inbox-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        key = P256.KeyAgreement.PrivateKey()
        try key.publicKey.x963Representation.write(to: container.appendingPathComponent(InboxFormat.publicKeyFile))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: container)
        super.tearDown()
    }

    private var inbox: URL { InboxFolderRules.inbox(in: container) }

    private func writer(now: Date = Date()) throws -> InboxJobWriter {
        try InboxJobWriter(container: container, recipient: try InboxJobWriter.publicKey(container: container), now: now)
    }

    private func randomData(_ n: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &g) })
    }

    private func allBytesOnDisk() throws -> Data {
        var out = Data()
        let e = FileManager.default.enumerator(at: container, includingPropertiesForKeys: nil)
        while let url = e?.nextObject() as? URL {
            if let d = try? Data(contentsOf: url) { out.append(d) }
        }
        return out
    }

    // MARK: T11 HPKE round trip

    func testChunkedThreeMegabyteFileRoundTripsInMemory() throws {
        let big = randomData(3 * 1024 * 1024 + 123)
        let src = container.appendingPathComponent("src.bin")
        try big.write(to: src)
        let w = try writer()
        try w.addFile(at: src, kind: "pdf", uti: "com.adobe.pdf", name: "timetable.pdf")
        try w.addData(Data("Room 2.14 Thursday".utf8), kind: "text", uti: "public.plain-text", name: nil)
        let dir = try w.commit(timezone: "Europe/London", textTruncated: false)

        XCTAssertEqual(dir.lastPathComponent, w.jobId)
        XCTAssertFalse(FileManager.default.fileExists(atPath: w.tmpDir.path), "the .tmp- folder was renamed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(InboxFormat.jobFile).path))

        // 3 MiB + 123 bytes = 4 chunks of <= 1 MiB.
        let file = try Data(contentsOf: dir.appendingPathComponent(InboxFormat.itemFileName(0)))
        XCTAssertGreaterThan(file.count, big.count)
        XCTAssertEqual(file.prefix(4), InboxFormat.magic)

        let opened = try InboxOpener.openJob(at: dir, key: key)
        XCTAssertEqual(opened.payloads.count, 2)
        XCTAssertEqual(opened.payloads[0], big)
        XCTAssertEqual(String(decoding: opened.payloads[1], as: UTF8.self), "Room 2.14 Thursday")
        XCTAssertEqual(opened.meta.timezone, "Europe/London")
        XCTAssertEqual(opened.meta.origin, "share")
        XCTAssertEqual(opened.meta.items[0].sha256, InboxFormat.hex(SHA256.hash(data: big)))
        XCTAssertEqual(opened.meta.items[0].bytes, big.count)
        XCTAssertEqual(opened.meta.items[0].name, "timetable.pdf")
    }

    func testEmptyAndExactChunkSizesRoundTrip() throws {
        for size in [0, 1, InboxFormat.chunkBytes, InboxFormat.chunkBytes + 1, 2 * InboxFormat.chunkBytes] {
            let data = randomData(size)
            let w = try writer()
            try w.addData(data, kind: "image", uti: "public.jpeg", name: nil)
            let dir = try w.commit(timezone: "UTC", textTruncated: false)
            XCTAssertEqual(try InboxOpener.openJob(at: dir, key: key).payloads.first, data, "size \(size)")
        }
    }

    func testNoPlaintextOrNamesReachTheAppGroup() throws {
        let marker = "STUDENT-NUMBER-20481234-CHEM-LAB"
        let w = try writer()
        try w.addData(Data(String(repeating: marker + "\n", count: 50).utf8), kind: "text", uti: "public.plain-text",
                      name: "my-secret-name.txt")
        try w.commit(timezone: "Europe/London", textTruncated: true)
        let disk = try allBytesOnDisk()
        for needle in [marker, "my-secret-name", "Europe/London", "public.plain-text"] {
            XCTAssertNil(disk.range(of: Data(needle.utf8)), "\(needle) must not be readable on disk")
        }
    }

    func testTruncatedReorderedOrWrongKeyNeverOpens() throws {
        let data = randomData(2 * InboxFormat.chunkBytes + 10)
        let w = try writer()
        try w.addData(data, kind: "image", uti: "public.jpeg", name: nil)
        let dir = try w.commit(timezone: "UTC", textTruncated: false)
        let file = try Data(contentsOf: dir.appendingPathComponent(InboxFormat.itemFileName(0)))

        // Wrong key.
        XCTAssertThrowsError(try InboxOpener.openItem(file, key: P256.KeyAgreement.PrivateKey(), jobId: w.jobId, itemIndex: 0)) {
            XCTAssertEqual($0 as? InboxOpenError, .authentication)
        }
        // Another job id or item index (a swapped file).
        XCTAssertThrowsError(try InboxOpener.openItem(file, key: key, jobId: UUID().uuidString, itemIndex: 0))
        XCTAssertThrowsError(try InboxOpener.openItem(file, key: key, jobId: w.jobId, itemIndex: 1))
        // Last chunk dropped: the previous chunk was not sealed as final.
        let lastLen = 4 + 10 + 16
        XCTAssertThrowsError(try InboxOpener.openItem(file.prefix(file.count - lastLen), key: key, jobId: w.jobId, itemIndex: 0))
        // One flipped byte.
        var flipped = file
        flipped[flipped.count - 5] ^= 0x01
        XCTAssertThrowsError(try InboxOpener.openItem(flipped, key: key, jobId: w.jobId, itemIndex: 0))
        // The whole job with the wrong key is an authentication failure, which the drain deletes.
        XCTAssertThrowsError(try InboxOpener.openJob(at: dir, key: P256.KeyAgreement.PrivateKey())) {
            XCTAssertEqual($0 as? InboxOpenError, .authentication)
            XCTAssertEqual(InboxDrainRule.disposition($0 as! InboxOpenError), .delete)
        }
    }

    func testSwappedItemFilesFailTheHashCheck() throws {
        let w = try writer()
        try w.addData(Data("one".utf8), kind: "text", uti: "public.plain-text", name: nil)
        try w.addData(Data("two".utf8), kind: "text", uti: "public.plain-text", name: nil)
        let dir = try w.commit(timezone: "UTC", textTruncated: false)
        let a = dir.appendingPathComponent(InboxFormat.itemFileName(0))
        let b = dir.appendingPathComponent(InboxFormat.itemFileName(1))
        let da = try Data(contentsOf: a), db = try Data(contentsOf: b)
        try db.write(to: a)
        try da.write(to: b)
        XCTAssertThrowsError(try InboxOpener.openJob(at: dir, key: key)) { XCTAssertEqual($0 as? InboxOpenError, .badFile) }
    }

    func testMissingPublicKeyIsTheOpenAsterLine() {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("m5inbox-nokey-\(UUID().uuidString)")
        XCTAssertThrowsError(try InboxJobWriter.publicKey(container: empty)) {
            XCTAssertEqual($0 as? InboxFormatError, .noKey)
            XCTAssertEqual(($0 as? InboxFormatError)?.line, "Open Aster once, then share again")
        }
    }

    // MARK: T11 drain rules

    func testTmpFolderIsNeverDrainedAndRemovedAfterAnHour() throws {
        let now = Date()
        let w = try writer(now: now)
        try w.addData(Data("x".utf8), kind: "text", uti: "public.plain-text", name: nil)
        // Not committed: still `.tmp-<id>`, even with a stray job.json inside.
        try Data("{}".utf8).write(to: w.tmpDir.appendingPathComponent(InboxFormat.jobFile))
        var scan = InboxFolderRules.scan(inbox: inbox, now: now)
        XCTAssertTrue(scan.committed.isEmpty)
        XCTAssertEqual(scan.pending.map(\.lastPathComponent), [w.tmpDir.lastPathComponent])
        XCTAssertTrue(scan.stale.isEmpty, "younger than an hour: left alone")
        scan = InboxFolderRules.scan(inbox: inbox, now: now.addingTimeInterval(InboxFormat.tmpMaxAge + 60))
        XCTAssertTrue(scan.committed.isEmpty)
        XCTAssertEqual(scan.stale.map(\.lastPathComponent), [w.tmpDir.lastPathComponent])
    }

    func testFolderWithoutJobJsonIsNeverDrained() throws {
        let w = try writer()
        try w.addData(Data("x".utf8), kind: "text", uti: "public.plain-text", name: nil)
        let dir = try w.commit(timezone: "UTC", textTruncated: false)
        try FileManager.default.removeItem(at: dir.appendingPathComponent(InboxFormat.jobFile))
        let scan = InboxFolderRules.scan(inbox: inbox, now: Date())
        XCTAssertTrue(scan.committed.isEmpty)
        XCTAssertEqual(scan.pending.map(\.lastPathComponent), [dir.lastPathComponent])
        XCTAssertThrowsError(try InboxOpener.openJob(at: dir, key: key)) {
            XCTAssertEqual($0 as? InboxOpenError, .missingJobFile)
        }
        let later = InboxFolderRules.scan(inbox: inbox, now: Date().addingTimeInterval(InboxFormat.tmpMaxAge + 60))
        XCTAssertEqual(later.stale.map(\.lastPathComponent), [dir.lastPathComponent])
    }

    func testCommittedJobsAreListedAndStrayNamesIgnored() throws {
        let w1 = try writer()
        try w1.addData(Data("a".utf8), kind: "text", uti: "public.plain-text", name: nil)
        let d1 = try w1.commit(timezone: "UTC", textTruncated: false)
        try FileManager.default.createDirectory(at: inbox.appendingPathComponent("not-a-job"), withIntermediateDirectories: true)
        try Data().write(to: inbox.appendingPathComponent("stray.txt"))
        let scan = InboxFolderRules.scan(inbox: inbox, now: Date().addingTimeInterval(10 * 86_400))
        XCTAssertEqual(scan.committed.map(\.lastPathComponent), [d1.lastPathComponent],
                       "a job older than 7 days still waits (ciphertext)")
        XCTAssertFalse(scan.stale.contains { $0.lastPathComponent == "not-a-job" }, "never delete what is not ours")
    }

    func testClaimMarkerExcludesASecondDrain() throws {
        let w = try writer()
        try w.addData(Data("a".utf8), kind: "text", uti: "public.plain-text", name: nil)
        let dir = try w.commit(timezone: "UTC", textTruncated: false)
        let token = UUID().uuidString
        XCTAssertTrue(InboxFolderRules.claim(job: dir, token: token))
        XCTAssertFalse(InboxFolderRules.claim(job: dir, token: token), "a second drain in this process is excluded")
        // The marker is O_EXCL: it exists with this process's token.
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent(InboxFormat.claimFile), encoding: .utf8), token)
        InboxFolderRules.release(job: dir)
        XCTAssertTrue(InboxFolderRules.claim(job: dir, token: token), "released (kept for later): claimable again")
        // A marker left by a process that died mid-drain is taken over once by the next process.
        XCTAssertTrue(InboxFolderRules.claim(job: dir, token: UUID().uuidString))
        // Still committed after a claim: the drain decides; the claim marker is not job.json.
        XCTAssertEqual(InboxFolderRules.scan(inbox: inbox, now: Date()).committed.count, 1)
    }

    func testDispositionDeletesOnlyAfterTheDocumentCommit() {
        let id = UUID()
        XCTAssertEqual(InboxDrainRule.disposition(.accepted(documentIds: [id])), .delete)
        XCTAssertEqual(InboxDrainRule.disposition(.alreadySaved(documentId: id)), .delete)
        XCTAssertEqual(InboxDrainRule.disposition(.rereading(documentId: id)), .delete)
        XCTAssertEqual(InboxDrainRule.disposition(.refused(.memoryOff)), .keep, "Memory is off: the share waits")
        XCTAssertEqual(InboxDrainRule.disposition(.refused(.documentsFull)), .keep)
        XCTAssertEqual(InboxDrainRule.disposition(.refused(.failed)), .keep)
        XCTAssertEqual(InboxDrainRule.disposition(.refused(.unknown)), .keep)
        XCTAssertEqual(InboxDrainRule.disposition(.refused(.unsupported)), .delete)
        XCTAssertEqual(InboxDrainRule.disposition(.refused(.tooMany)), .delete)
        XCTAssertEqual(InboxDrainRule.disposition(.refused(.tooLarge)), .delete)
        XCTAssertEqual(InboxDrainRule.disposition(.missingJobFile), .keep)
    }

    // MARK: Mapping to ImportJob

    func testOpenedJobMapsToAShareImportJob() throws {
        let created = Date(timeIntervalSince1970: 1_790_000_000)
        let w = try writer(now: created)
        let jpeg = randomData(5_000)
        try w.addData(jpeg, kind: "image", uti: "public.jpeg", name: "IMG_1.jpeg")
        try w.addData(Data("hello".utf8), kind: "text", uti: "public.plain-text", name: nil)
        try w.addData(Data("https://example.ac.uk/timetable".utf8), kind: "url", uti: "public.url", name: nil)
        let page = InboxWebPage(title: "Sign in", url: "https://sso.example.ac.uk", text: "Username Password", hasPassword: true)
        try w.addData(try JSONEncoder().encode(page), kind: "url", uti: InboxFormat.webPageSignInUTI, name: nil)
        let dir = try w.commit(timezone: "Europe/London", textTruncated: true)

        let job = try XCTUnwrap(InboxJobMapping.importJob(try InboxOpener.openJob(at: dir, key: key)))
        XCTAssertEqual(job.id.uuidString, w.jobId)
        XCTAssertEqual(job.inboxJobId, w.jobId)
        XCTAssertEqual(job.origin, ImportOrigin.share)
        XCTAssertEqual(job.timezone, "Europe/London")
        XCTAssertTrue(job.textTruncated)
        XCTAssertEqual(job.createdAt.timeIntervalSince1970, created.timeIntervalSince1970, accuracy: 0.01)
        XCTAssertEqual(job.items.count, 4)
        XCTAssertEqual(job.items[0].kind, .image)
        XCTAssertEqual(job.items[0].data, jpeg)
        XCTAssertEqual(job.items[0].sha256, InboxFormat.hex(SHA256.hash(data: jpeg)))
        XCTAssertEqual(job.items[1].kind, .text)
        XCTAssertEqual(job.items[1].text, "hello")
        XCTAssertNil(job.items[1].data)
        XCTAssertEqual(job.items[2].kind, .url)
        XCTAssertEqual(job.items[2].url, "https://example.ac.uk/timetable")
        XCTAssertEqual(job.items[3].kind, .url)
        XCTAssertEqual(job.items[3].uti, InboxFormat.webPageSignInUTI, "hasPassword survives as the UTI")
        XCTAssertEqual(job.items[3].url, "https://sso.example.ac.uk")
        XCTAssertEqual(job.items[3].text, "Username Password")
        XCTAssertEqual(job.items[3].name, "Sign in")
    }

    func testShareSheetLines() {
        XCTAssertEqual(InboxShareLine.sent, "Sent to Aster")
        XCTAssertEqual(InboxFormatError.ioFailed.line, "Couldn't send · Try again")
        XCTAssertEqual(InboxFormatError.hashMismatch.line, "Couldn't send · Try again")
        XCTAssertEqual(InboxFormatError.tooMany.line, "Too many items · Up to 10 photos")
        XCTAssertEqual(InboxFormatError.pdfTooLarge.line, "PDF too large · Up to 25 MB")
        XCTAssertEqual(InboxFormatError.noKey.line, "Open Aster once, then share again")
        XCTAssertEqual(InboxFormat.appGroup, "group.app.aster.pocket.inbox")
        XCTAssertEqual(InboxFormat.darwinName, "app.aster.pocket.inbox")
    }

    // MARK: T11 the extension never touches the private key

    private static var iosRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    func testExtensionSourcesReferenceNoPrivateKeyAPI() throws {
        let root = Self.iosRoot
        let extDir = root.appendingPathComponent("AsterShareExtension")
        let names = try FileManager.default.contentsOfDirectory(atPath: extDir.path).filter { $0.hasSuffix(".swift") }
        XCTAssertEqual(Set(names), ["ShareViewController.swift", "InboxWriter.swift"])
        var files = names.map { extDir.appendingPathComponent($0) }
        files.append(root.appendingPathComponent("AsterPocket/Memory/Logic/InboxFormat.swift"))
        let forbidden = ["PrivateKey", "HPKE.Recipient", "Recipient(", "InboxKeyStore", "InboxOpener", "SecItem",
                         "kSecClass", "kSecAttr", "Keychain", "InboxDrainLogic", "rawRepresentation"]
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for token in forbidden {
                XCTAssertNil(text.range(of: token), "\(file.lastPathComponent) must not reference \(token)")
            }
        }
        // The project gives the extension exactly its folder plus InboxFormat.swift.
        let yml = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        let section = try XCTUnwrap(Self.targetSection(yml, "AsterShareExtension"))
        XCTAssertTrue(section.contains("- path: AsterShareExtension\n"))
        XCTAssertTrue(section.contains("- path: AsterPocket/Memory/Logic/InboxFormat.swift"))
        let paths = section.components(separatedBy: "\n").filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("- path:") }
        XCTAssertEqual(paths.count, 2, "no other app source reaches the extension")
        XCTAssertTrue(section.contains("APPLICATION_EXTENSION_API_ONLY: YES"))
        XCTAssertTrue(section.contains("PRODUCT_BUNDLE_IDENTIFIER: app.aster.pocket.share"))
    }

    /// The lines of one xcodegen target, up to the next target or top-level key.
    static func targetSection(_ yml: String, _ name: String) -> String? {
        guard let start = yml.range(of: "\n  \(name):\n") else { return nil }
        var out: [String] = []
        for line in yml[start.upperBound...].components(separatedBy: "\n") {
            let indent = line.prefix { $0 == " " }.count
            let body = line.dropFirst(indent)
            if !body.isEmpty, !body.hasPrefix("#"), indent <= 2 { break }
            out.append(line)
        }
        return out.joined(separator: "\n")
    }
}
