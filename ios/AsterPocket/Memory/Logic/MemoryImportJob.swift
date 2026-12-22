// Patch M5 import job rules (docs/memory-import-m5/SPEC.md rev 2 §3.3-§3.5, §4.3, §8). Owner P5. Pure (Foundation +
// CryptoKit), compiled into AsterPocketTests.
//
// - Accept: memory off / the document cap / same bytes (already saved, or re-read a failed or stale document).
// - Job grouping: one job is one set; jobs from the same origin within 10 minutes of each other join (union).
// - Backoff 1 min, 5 min, 30 min, 6 h; after 14 days of failures `failed` ("Not read · Try again"), never
//   "Reading…" forever. A 404 from an old server keeps the job queued.
// - Fast hint (timetable), OCR digit normalisation inside room and time tokens, input order, sign-in detection.
// - `look(purpose: remember)`: capture, commit, then `saved`; 8 s deadline on the capture.
// Nothing here logs text, titles or URLs. Nothing here is hardware-verified.

import CryptoKit
import Foundation

// MARK: - Hashing

enum ImportHash {
    /// Hex SHA-256 of the original bytes (`MemoryDocument.sha256`).
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Streaming hash of a file (1 MiB reads); nil when it cannot be read.
    static func sha256Hex(fileURL: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data?
            do { chunk = try handle.read(upToCount: 1 << 20) } catch { return nil }
            guard let chunk, !chunk.isEmpty else { break }   // nil or empty = end of file
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Hash of a text or URL item (its UTF-8 bytes).
    static func sha256Hex(text: String) -> String { sha256Hex(Data(text.utf8)) }
}

// MARK: - Accept (SPEC §3.5 step 1)

enum ImportItemDecision: Equatable, Sendable {
    /// A new document row.
    case new
    /// Same bytes, `done` or `partial`: "Already saved", nothing changes.
    case alreadySaved(UUID)
    /// Same bytes, `failed` / `unreadable` / `reading` older than 10 minutes: re-read that document (no new row).
    case reread(UUID)
    /// Same bytes and still being read (fresh), or waiting (locked, needs sign-in): nothing new, it is in hand.
    case inProgress(UUID)
}

enum ImportAcceptRules {
    /// A `reading` document older than this is stale and may be re-read.
    static let staleReadingSeconds: Double = 600
    /// Share Extension caps (SPEC §3.1): 10 images, 3 PDFs, 25 MB per PDF.
    static let maxPDFBytes = 25 * 1024 * 1024

    /// Memory off or not ready -> `.memoryOff` ("Couldn't save · Memory is off"); never "Saved".
    static func gate(vaultReady: Bool, memoryPathIsVault: Bool, flagMemoryImport: Bool) -> ImportRefusal? {
        vaultReady && memoryPathIsVault && flagMemoryImport ? nil : .memoryOff
    }

    /// Job shape: too many items, a PDF over 25 MB, nothing importable.
    static func validate(_ job: ImportJob, sizes: [Int?]) -> ImportRefusal? {
        guard !job.items.isEmpty else { return .unsupported }
        let images = job.items.filter { $0.kind == .image }.count
        let pdfs = job.items.filter { $0.kind == .pdf }.count
        if images > ImportJob.maxImages || pdfs > ImportJob.maxPDFs { return .tooMany }
        for (item, size) in zip(job.items, sizes) where item.kind == .pdf {
            if let size, size > maxPDFBytes { return .tooLarge }
        }
        if job.items.contains(where: { $0.kind == .unknown }) { return .unsupported }
        return nil
    }

    /// Same-bytes rule for one item.
    static func decide(sha256: String, existing: [MemoryDocument], now: Date) -> ImportItemDecision {
        guard let doc = existing.filter({ $0.sha256 == sha256 }).max(by: { $0.createdAt < $1.createdAt }) else { return .new }
        switch doc.status {
        case .done, .partial:
            return .alreadySaved(doc.id)
        case .failed, .unreadable:
            return .reread(doc.id)
        case .reading:
            let last = doc.lastAttemptAt ?? doc.createdAt
            return now.timeIntervalSince(last) > staleReadingSeconds ? .reread(doc.id) : .inProgress(doc.id)
        case .locked, .needsSignIn, .unknown:
            return .inProgress(doc.id)
        }
    }

    /// The document cap: refuses when the NEW rows would pass `MemoryLimits.documents`.
    static func capRefusal(documentCount: Int, newRows: Int) -> ImportRefusal? {
        newRows > 0 && documentCount + newRows > MemoryLimits.documents ? .documentsFull : nil
    }

    /// What `submit` answers once the rows are committed. `.accepted` only when at least one NEW row committed.
    static func combine(decisions: [ImportItemDecision], committed: [UUID]) -> ImportAccept {
        if !committed.isEmpty { return .accepted(documentIds: committed) }
        for d in decisions { if case .reread(let id) = d { return .rereading(documentId: id) } }
        for d in decisions { if case .inProgress(let id) = d { return .rereading(documentId: id) } }
        for d in decisions { if case .alreadySaved(let id) = d { return .alreadySaved(documentId: id) } }
        return .refused(.failed)
    }
}

// MARK: - Job grouping (SPEC §3.5 step 1, §4.6 rule 2)

/// An open job group: its set id and the time of its latest job (chained joins).
struct ImportJobGroup: Codable, Equatable, Sendable {
    let setId: UUID
    let origin: String
    var lastJobAt: Date
}

enum ImportJobGrouping {
    static let joinSeconds: Double = 600

    /// The group a new job from `origin` at `at` joins (same origin, within 10 minutes of that group's last job).
    static func join(origin: String, at: Date, groups: [ImportJobGroup]) -> ImportJobGroup? {
        groups.filter { $0.origin == origin && abs(at.timeIntervalSince($0.lastJobAt)) <= joinSeconds }
            .max { $0.lastJobAt < $1.lastJobAt }
    }

    /// Groups older than the join window are closed.
    static func prune(_ groups: [ImportJobGroup], now: Date) -> [ImportJobGroup] {
        groups.filter { now.timeIntervalSince($0.lastJobAt) <= joinSeconds }
    }
}

// MARK: - Backoff and status (SPEC §3.5 step 6)

enum ImportBackoff {
    /// Wait after the 1st, 2nd, 3rd and later failure.
    static let delays: [Double] = [60, 300, 1_800, 21_600]
    /// After this long without a read the document is `failed`.
    static let giveUpSeconds: Double = 14 * 24 * 3600

    static func delay(afterFailures n: Int) -> Double {
        guard n > 0 else { return 0 }
        return delays[min(n - 1, delays.count - 1)]
    }

    /// When the next read may start (`attempts` = failures so far).
    static func nextAttempt(_ doc: MemoryDocument) -> Date {
        guard doc.attempts > 0, let last = doc.lastAttemptAt else { return doc.createdAt }
        return last.addingTimeInterval(delay(afterFailures: doc.attempts))
    }

    static func isDue(_ doc: MemoryDocument, now: Date) -> Bool {
        doc.status == .reading && nextAttempt(doc) <= now
    }

    /// 14 days of failures: `failed` ("Not read · Try again"), never "Reading…" forever.
    static func hasGivenUp(_ doc: MemoryDocument, now: Date) -> Bool {
        doc.status == .reading && doc.attempts > 0 && now.timeIntervalSince(doc.createdAt) >= giveUpSeconds
    }
}

/// The few status lines the importer itself writes into `MemoryDocument.statusLine` (SPEC §8 wording; every other
/// line is `MemoryPresentation`'s, P2, keyed on `DocStatus`).
enum ImportStatusLine {
    /// A 404 from a server without the import route: the job stays queued.
    /// Step 6: one spelling with the Memory page's `MemoryImportCopy.waitingForServer` (curly apostrophe), which the
    /// page compares against; the straight one made the row read "Reading…".
    static let waitingForServer = "Waiting for Aster\u{2019}s server update"
    /// More than 30 % of the entries dropped, or a reader hit its 150-entry cap.
    static let someNotRead = "Some classes couldn\u{2019}t be read \u{00B7} Re-read"
    static let needsSignIn = "Page needs sign-in · Share a screenshot"
    static let locked = "Locked PDF · Unlock"
}

// MARK: - Fast hint and OCR text (SPEC §3.5 steps 3 and 5)

enum ImportHint {
    static let weekdayWords: [String: Int] = [
        "monday": 1, "mon": 1, "tuesday": 2, "tue": 2, "tues": 2, "wednesday": 3, "wed": 3, "thursday": 4, "thu": 4,
        "thur": 4, "thurs": 4, "friday": 5, "fri": 5, "saturday": 6, "sat": 6, "sunday": 7, "sun": 7,
    ]

    /// `hint = timetable` when the fast OCR text has >= 3 distinct weekday names and >= 4 time tokens.
    static func isTimetable(_ text: String) -> Bool {
        let words = text.lowercased().split { !$0.isLetter }.map(String.init)
        let days = Set(words.compactMap { weekdayWords[$0] })
        return days.count >= 3 && MemoryImportGuards.timeTokenCount(in: text) >= 4
    }
}

enum ImportOCRText {
    private static let tokenRegex = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])([A-Z]?)([0-9Ol][0-9Ol.:\-]*)(?![A-Za-z0-9])"#)

    /// Digits are normalised only inside room and time tokens (`O` -> `0`, `l` -> `1` within `[A-Z]?\d[\d.\-]*` and
    /// time patterns); words are left alone (language correction stays on for titles).
    static func normaliseDigits(_ text: String) -> String {
        let ns = text as NSString
        var out = text
        for match in tokenRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let body = ns.substring(with: match.range(at: 2))
            guard body.contains(where: \.isNumber), body.contains(where: { $0 == "O" || $0 == "l" }) else { continue }
            let fixed = body.replacingOccurrences(of: "O", with: "0").replacingOccurrences(of: "l", with: "1")
            if let r = Range(match.range(at: 2), in: out) { out.replaceSubrange(r, with: fixed) }
        }
        return out
    }
}

// MARK: - Input order and sign-in pages (SPEC §3.4)

enum ImportInputOrder {
    /// What one share is read from: PDF data, then an image, then the preprocessed page text, then a URL fetch
    /// (only when nothing else arrived).
    enum Source: Equatable, Sendable { case pdf(Int), image(Int), pageText(Int), fetch(Int), text(Int), ical(Int), none }

    static func primary(_ items: [ImportJobItem]) -> Source {
        if let i = items.firstIndex(where: { $0.kind == .ical }) { return .ical(i) }
        if let i = items.firstIndex(where: { $0.kind == .pdf }) { return .pdf(i) }
        if let i = items.firstIndex(where: { $0.kind == .image }) { return .image(i) }
        if let i = items.firstIndex(where: { $0.kind == .url && $0.text?.isEmpty == false }) { return .pageText(i) }
        if let i = items.firstIndex(where: { $0.kind == .text }) { return .text(i) }
        if let i = items.firstIndex(where: { $0.kind == .url && isFetchable($0.url) }) { return .fetch(i) }
        return .none
    }

    /// https or a `webcal:` feed only; never another scheme.
    static func isFetchable(_ url: String?) -> Bool {
        guard let url, let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased() else { return false }
        return (scheme == "https" || scheme == "webcal") && parsed.host?.isEmpty == false
    }

    /// `webcal://host/x.ics` -> `https://host/x.ics`; an https `.ics` link stays.
    static func feedURL(_ url: String) -> URL? {
        guard var comps = URLComponents(string: url), let scheme = comps.scheme?.lowercased() else { return nil }
        if scheme == "webcal" { comps.scheme = "https" } else if scheme != "https" { return nil }
        return comps.url
    }

    static func isFeed(_ url: String?) -> Bool {
        guard let url, let parsed = URL(string: url) else { return false }
        return parsed.scheme?.lowercased() == "webcal" || parsed.path.lowercased().hasSuffix(".ics")
    }
}

enum ImportLoginDetector {
    static let maxWords = 300
    private static let regex = try! NSRegularExpression(pattern: #"sign in|log in|login|single sign-on|authenticate"#,
                                                        options: [.caseInsensitive])

    /// A password field, or a title / first heading that looks like a sign-in page, with under 300 words of text
    /// -> `needsSignIn` ("Page needs sign-in · Share a screenshot"); no read is sent.
    static func needsSignIn(title: String?, text: String, hasPassword: Bool) -> Bool {
        let words = text.split { $0.isWhitespace }.count
        guard words < maxWords else { return false }
        if hasPassword { return true }
        let heading = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        for candidate in [title ?? "", heading] where !candidate.isEmpty {
            let ns = candidate as NSString
            if regex.firstMatch(in: candidate, range: NSRange(location: 0, length: ns.length)) != nil { return true }
        }
        return false
    }
}

// MARK: - look(purpose: remember) (SPEC §3.3)

enum LookPurpose: String, Sendable {
    case ask, remember

    /// The tool argument; anything else (or missing) is `ask`.
    static func parse(_ value: String?) -> LookPurpose { value.flatMap(LookPurpose.init(rawValue:)) ?? .ask }
}

enum LookRememberLine {
    static let cameraBusy = "Camera's busy, try again"
    static let noPhoto = "Couldn't take the photo"
    static let memoryOff = "Memory is off"
    /// Review fix: "remember this" while the conversation is off the record.
    static let offRecord = "Off the record, not saved"
    static let memoryFull = "Memory full · Tidy up on phone"
    /// `remember` with only a deictic phrase and no `look` in the session (P3's executor says it).
    static let cameraOff = "Camera's off here, share it from your phone."
    /// Track cal: "remember this" with the camera while "Send things to memory" is off (import on for the calendar).
    static let importOff = "I can't save photos to memory yet. Tell me what to remember."
}

/// A capture that failed with one of the fixed lines.
struct LookRememberCaptureError: Error, Equatable {
    let line: String
}

enum LookRemember {
    /// From the call to the photo (capture is 0.7-6 s; with HFP active it may never arrive).
    static let deadlineSeconds: Double = 8

    static let savedOutput: JSONValue = ["status": "saved"]

    static func failedOutput(_ line: String) -> JSONValue { ["status": "failed", "line": .string(line)] }

    /// Review fix: checked BEFORE any capture. Off the record, memory off, or a vault that cannot write refuses
    /// `remember` with its line; nothing is captured, stored or uploaded. nil = go ahead.
    static func modeRefusal(offRecord: Bool, memoryRefusal: MemoryToolError?) -> JSONValue? {
        if offRecord { return failedOutput(LookRememberLine.offRecord) }
        switch memoryRefusal {
        case nil: return nil
        case .offRecord?: return failedOutput(LookRememberLine.offRecord)
        default: return failedOutput(LookRememberLine.memoryOff)
        }
    }

    /// The tool output for a commit result: `saved` ONLY when the document row was committed (or the same bytes were
    /// already stored); otherwise `failed` with its fixed line.
    static func output(for accept: ImportAccept) -> JSONValue {
        switch accept {
        case .accepted, .alreadySaved, .rereading: return savedOutput
        case .refused(.memoryOff): return failedOutput(LookRememberLine.memoryOff)
        case .refused(.documentsFull): return failedOutput(LookRememberLine.memoryFull)
        case .refused: return failedOutput(LookRememberLine.noPhoto)
        }
    }

    /// Capture within the deadline, then commit (the commit always runs to its end once the photo arrived, so the
    /// answer is never "failed" for something that was saved). A late photo after the deadline is dropped.
    /// Round-2 review fix: `recheck` runs again after the capture (up to 8 s later), just before the commit; a refusal
    /// then (the wearer went off the record, or memory went off) drops the photo and commits nothing.
    @MainActor
    static func run(deadline: Double = deadlineSeconds,
                    capture: @escaping @MainActor () async throws -> Data,
                    recheck: @escaping @MainActor () -> JSONValue? = { nil },
                    commit: @escaping @MainActor (Data) async -> ImportAccept) async -> (output: JSONValue, accept: ImportAccept?) {
        let photo = await captureWithin(deadline: deadline, capture: capture)
        switch photo {
        case .failure(let error):
            return (failedOutput(error.line), nil)
        case .success(let data):
            if let refused = recheck() { return (refused, .refused(.memoryOff)) }
            let accept = await commit(data)
            return (output(for: accept), accept)
        }
    }

    @MainActor
    private static func captureWithin(deadline: Double, capture: @escaping @MainActor () async throws -> Data)
        async -> Result<Data, LookRememberCaptureError> {
        await withCheckedContinuation { (continuation: CheckedContinuation<Result<Data, LookRememberCaptureError>, Never>) in
            let once = LookRememberOnce(continuation)
            let worker = Task { @MainActor in
                do {
                    let data = try await capture()
                    once.resume(data.isEmpty ? .failure(LookRememberCaptureError(line: LookRememberLine.noPhoto)) : .success(data))
                } catch let error as LookRememberCaptureError {
                    once.resume(.failure(error))
                } catch {
                    once.resume(.failure(LookRememberCaptureError(line: LookRememberLine.noPhoto)))
                }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(0, deadline) * 1_000_000_000))
                if once.resume(.failure(LookRememberCaptureError(line: LookRememberLine.noPhoto))) { worker.cancel() }
            }
        }
    }
}

/// Resumes a continuation exactly once (capture versus deadline).
@MainActor
private final class LookRememberOnce {
    private var continuation: CheckedContinuation<Result<Data, LookRememberCaptureError>, Never>?

    init(_ continuation: CheckedContinuation<Result<Data, LookRememberCaptureError>, Never>) {
        self.continuation = continuation
    }

    @discardableResult
    func resume(_ value: Result<Data, LookRememberCaptureError>) -> Bool {
        guard let c = continuation else { return false }
        continuation = nil
        c.resume(returning: value)
        return true
    }
}

// MARK: - Thumbnail budget (SPEC §2.3, T9)

enum ImportThumbBudget {
    /// JPEG qualities tried in order (q0.5 first, SPEC §2.3).
    static let qualities: [Double] = [0.5, 0.4, 0.3, 0.2, 0.1]

    /// The first encoding that fits `MemoryLimits.thumbBytes`; nil = dropped (the row shows a kind icon).
    static func fit(maxBytes: Int = MemoryLimits.thumbBytes, encode: (Double) -> Data?) -> Data? {
        for q in qualities {
            if let data = encode(q), !data.isEmpty, data.count <= maxBytes { return data }
        }
        return nil
    }
}
