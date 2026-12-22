// Patch M5 MemoryImporter (docs/memory-import-m5/SPEC.md rev 2 §3.5, §3.4, §4.1, §4.3, §4.5). Owner P5. App-only
// (`@MainActor`). Every input ends here: the inbox drain (P1), the Add menu (P2) and `look(purpose: remember)` (P5).
//
// 1. Accept: memory off / not ready / flag off -> `.refused(.memoryOff)` ("Couldn't save · Memory is off"); the
//    1,000-document cap -> `.refused(.documentsFull)`; same bytes -> "Already saved" or a re-read of that document.
//    Jobs from the same origin within 10 minutes join one set.
// 2. Commit the document row + its <= 3 KB thumb + the encrypted original. THIS is the "Saved" moment: `submit`
//    returns `.accepted` only after the vault committed the row. Nothing here ever says "Saved" before that.
// 3-6. In the background, one job at a time, never on the turn path: fast hint, upload the read request at once,
//    accurate OCR concurrently on the phone (never uploaded), backoff 1 min / 5 min / 30 min / 6 h, `failed` after
//    14 days; a missing route (403 `device_scope` from the M4 server, 404 from older ones) keeps the job queued
//    ("Waiting for Aster's server update").
// 7. Apply: facts (`.autoLearned` + `importOrigin` + `documentId`), the set through the schedule merge seam
//    (`Environment.applySchedule`, P3's `ScheduleMerge.apply` once the integrator wires it), the document's title,
//    kind, summary and status. A finished import never speaks.
// iCal files and feeds are parsed on the phone (no model). Sign-in pages are never sent.
// Logs: counts, codes, sizes and ms. Never a title, room, OCR text, thumbnail, URL or host.
// Nothing here is hardware-verified; the read route needs the M5 backend (not deployed).

import CoreGraphics
import Foundation
import PDFKit

/// A read error that carries the server's code (`AsterAPIError` conforms in `MemoryImportAPI.swift`, app-only), so this
/// file compiles into AsterPocketTests too (review fix: the in-flight read races are tested against the real importer).
protocol ImportReadError: Error {
    var code: String { get }
}

@MainActor
final class MemoryImporter {
    /// The app's importer (configured by `AppModel.startMemoryImport()`; the look-remember branch uses it).
    static let shared = MemoryImporter()

    struct Environment {
        var vault: MemoryVault
        var docs: MemoryDocStore
        var memoryPathIsVault: @MainActor () -> Bool
        var flagOn: @MainActor () -> Bool
        /// The read call (`AsterAPI.memoryImport`); nil = no server (reads wait).
        var read: (@MainActor ([String: JSONValue]) async throws -> JSONValue)?
        /// P3's `ScheduleMerge.apply` once wired; the fallback unions one job into one set.
        var applySchedule: ImportScheduleApplier = { ImportScheduleFallback.apply($0, $1) }
        /// P3's latest-note link for a saved set (SPEC §5.6 "at import").
        var linkNotes: (@MainActor (UUID) -> Void)? = nil
        /// Tell `UpcomingSource` and the Memory page (SPEC §3.5 step 7).
        var onScheduleChanged: (@MainActor () -> Void)? = nil
        /// A glasses photo came back unreadable: the lens shows "Couldn't read that photo · Try closer" once.
        var onUnreadableGlassesPhoto: (@MainActor (UUID) -> Void)? = nil
        var log: @MainActor (String, [String: JSONValue]) -> Void = { _, _ in }
        var now: @MainActor () -> Date = { Date() }
    }

    private(set) var env: Environment?
    private var groups: [ImportJobGroup] = []
    private var queue: [UUID] = []
    private var running = false
    /// Originals of documents being read in this process (also kept when the encrypted copy could not be stored).
    private var cache: [UUID: Data] = [:]
    /// The job's time zone per document (the request's `timezone`).
    private var timezones: [UUID: String] = [:]
    /// Passwords of PDFs that unlocked but stay encrypted (renders only); RAM, this process only, never logged.
    private var pdfPasswords: [UUID: String] = [:]
    private var wake: Task<Void, Never>?
    /// Bumped by `reset()` (Forget everything): a read in flight drops its results.
    private var epoch = 0

    static let placeholderTitles: Set<String> = ["Photo", "PDF", "Text", "Web page", "Calendar file", "Glasses photo"]

    init() {}

    var isConfigured: Bool { env != nil }
    /// Nothing queued and no read running (tests).
    var isIdle: Bool { !running && queue.isEmpty }

    func configure(_ environment: Environment) {
        env = environment
    }

    /// The route is missing on this server (M4 answers 403 `device_scope`, older ones 404 `not_found`): the job waits
    /// for the server update instead of failing.
    nonisolated static func routeMissing(_ code: String) -> Bool { code == "not_found" || code == "device_scope" }

    /// Forget everything (`vault.onWipe`): drops every decrypted original, PDF password, time zone, open group and
    /// queued read. A read in flight sees the new epoch (and the vault's new generation) and writes nothing.
    func reset() {
        epoch += 1
        cache = [:]
        pdfPasswords = [:]
        timezones = [:]
        groups = []
        queue = []
        wake?.cancel()
        wake = nil
    }

    /// The read that started at (`generation`, `epoch`) may still write: no Forget everything since.
    private func current(_ generation: Int, _ epoch: Int) -> Bool {
        guard let env, Self.enabled(env) else { return false }
        return env.vault.importReady && env.vault.importGeneration == generation && self.epoch == epoch
    }

    /// Round-2 review fix: `flagMemoryImport` off (or memory not on the vault path) stops queued reads too, not only
    /// new shares. Queued documents stay as they are (status `reading`) and are read once the flag is back on.
    private static func enabled(_ env: Environment) -> Bool { env.flagOn() && env.memoryPathIsVault() }

    /// The documents of a read that still exist (a delete or Undo while it ran removes them).
    private func live(_ docs: [MemoryDocument]) -> [MemoryDocument] {
        guard let vault = env?.vault else { return [] }
        return docs.filter { vault.document(id: $0.id) != nil }
    }

    // MARK: Submit (SPEC §3.5 steps 1-2)

    /// Accepts one job and returns once the accept step and the document commit ran. Reading continues in the
    /// background; a finished import never speaks.
    func submit(_ job: ImportJob) async -> ImportAccept {
        await submitDetailed(job).accept
    }

    /// `submit`, plus whether every item's bytes are now held by the phone (`durable`): each new document committed
    /// WITH its encrypted original, and a re-read document has its original. The inbox deletes a shared job only when
    /// it is durable (review fix: a commit whose original could not be stored lives in RAM only until it is read).
    func submitDetailed(_ job: ImportJob) async -> (accept: ImportAccept, durable: Bool) {
        guard let env else { return (.refused(.memoryOff), false) }
        let started = Date()
        let vault = env.vault
        if let refusal = ImportAcceptRules.gate(vaultReady: vault.importReady, memoryPathIsVault: env.memoryPathIsVault(),
                                                flagMemoryImport: env.flagOn()) {
            env.log("memory_import_submit", ["ok": false, "code": .string(refusal.rawValue), "items": .int(job.items.count)])
            return (.refused(refusal), false)
        }
        let originals = job.items.map(Self.originalBytes)
        if let refusal = ImportAcceptRules.validate(job, sizes: originals.map { $0?.count }) {
            env.log("memory_import_submit", ["ok": false, "code": .string(refusal.rawValue), "items": .int(job.items.count)])
            return (.refused(refusal), false)
        }
        let now = env.now()
        var decisions: [ImportItemDecision] = []
        var hashes: [String?] = []
        for data in originals {
            guard let data else {
                decisions.append(.new)
                hashes.append(nil)
                continue
            }
            let sha = ImportHash.sha256Hex(data)
            hashes.append(sha)
            // Two items of the same job with the same bytes: the second is the first.
            if let i = hashes.dropLast().firstIndex(where: { $0 == sha }), case .new = decisions[i] {
                decisions.append(.inProgress(UUID()))
                continue
            }
            decisions.append(ImportAcceptRules.decide(sha256: sha, existing: vault.documents(sha256: sha), now: now))
        }
        let newCount = zip(decisions, originals).filter { if case .new = $0.0 { return $0.1 != nil }; return false }.count
        if let refusal = ImportAcceptRules.capRefusal(documentCount: vault.documentCount, newRows: newCount) {
            env.log("memory_import_submit", ["ok": false, "code": .string(refusal.rawValue), "items": .int(job.items.count)])
            return (.refused(refusal), false)
        }
        // One job is one set; the same origin within 10 minutes joins the open group (SPEC §4.6 rule 2).
        groups = ImportJobGrouping.prune(groups, now: now)
        let group: ImportJobGroup
        if var joined = ImportJobGrouping.join(origin: job.origin, at: now, groups: groups) {
            joined.lastJobAt = now
            groups.removeAll { $0.setId == joined.setId }
            groups.append(joined)
            group = joined
        } else {
            group = ImportJobGroup(setId: UUID(), origin: job.origin, lastJobAt: now)
            groups.append(group)
        }
        var committed: [UUID] = []
        var keys = Set<UUID>()
        var failure: ImportRefusal?
        var durable = true
        for (index, item) in job.items.enumerated() {
            switch decisions[index] {
            case .new:
                guard let data = originals[index], let sha = hashes[index] else { failure = failure ?? .unsupported; continue }
                let docId = UUID()
                let stored = env.docs.store(data, docId: docId)
                let doc = MemoryDocument(
                    id: docId, importOrigin: Self.origin(for: item, job: job), kind: item.kind,
                    title: Self.placeholderTitle(item, origin: job.origin), kindGuess: nil, summary: nil, createdAt: now,
                    updatedAt: now, mime: Self.mime(item), pageCount: item.kind == .pdf ? ImportPDF.info(data)?.pageCount : nil,
                    sha256: sha, thumbId: nil, textPartIds: [], scheduleSetId: group.setId, factIds: [], status: .reading,
                    statusLine: nil, attempts: 0, lastAttemptAt: nil, originalStored: stored,
                    url: item.kind == .url ? item.url.flatMap { $0.count <= MemoryDocument.urlChars ? $0 : nil } : nil)
                do {
                    try vault.commitDocument(doc, thumbJPEG: Self.thumbnail(item.kind, data: data))
                } catch MemoryVaultRuleError.documentsFull {
                    if stored { env.docs.delete(docId: docId) }
                    failure = failure ?? .documentsFull
                    continue
                } catch {
                    if stored { env.docs.delete(docId: docId) }
                    failure = failure ?? .failed
                    continue
                }
                cache[docId] = data
                timezones[docId] = job.timezone
                committed.append(docId)
                keys.insert(group.setId)
                if !stored { durable = false }
            case .reread(let id):
                // Review fix: a document whose original was never stored takes the incoming bytes as its original.
                if let data = originals[index], !keepOriginal(data, documentId: id, timezone: job.timezone) { durable = false }
                if restartRead(id) { keys.insert(vault.document(id: id)?.scheduleSetId ?? id) } else { durable = false }
            case .inProgress(let id):
                if vault.document(id: id) != nil, let data = originals[index],
                   !keepOriginal(data, documentId: id, timezone: job.timezone) { durable = false }
            case .alreadySaved(let id):
                // Round-2 review fix: a finished document whose original was never stored takes the bytes the inbox
                // still holds; otherwise the job is not durable and stays in the inbox.
                if vault.document(id: id) != nil, let data = originals[index] {
                    let hadCache = cache[id] != nil, hadZone = timezones[id] != nil
                    if !keepOriginal(data, documentId: id, timezone: job.timezone) { durable = false }
                    // Nothing will read it again: do not hold the bytes in RAM.
                    if !hadCache { cache[id] = nil }
                    if !hadZone { timezones[id] = nil }
                }
            }
        }
        if failure != nil { durable = false }
        let result = committed.isEmpty && failure != nil && !decisions.contains(where: {
            if case .new = $0 { return false }
            return true
        }) ? .refused(failure ?? .failed) : ImportAcceptRules.combine(decisions: decisions, committed: committed)
        env.log("memory_import_submit", ["ok": .bool(!committed.isEmpty), "items": .int(job.items.count),
                                         "new": .int(committed.count), "origin": .string(job.origin),
                                         "ms": .int(Int(Date().timeIntervalSince(started) * 1000))])
        for key in keys { enqueue(key) }
        return (result, durable)
    }

    /// Makes sure a document has its original: stored already, or stored now from these bytes (RAM copy kept for
    /// the read either way). False when the bytes are still only in RAM.
    private func keepOriginal(_ data: Data, documentId: UUID, timezone: String) -> Bool {
        guard let env, let doc = env.vault.document(id: documentId) else { return false }
        if doc.originalStored, env.docs.has(docId: documentId) { return true }
        if cache[documentId] == nil { cache[documentId] = data }
        if timezones[documentId] == nil { timezones[documentId] = timezone }
        guard env.docs.store(data, docId: documentId) else { return false }
        _ = try? env.vault.updateDocument(id: documentId) { $0.originalStored = true }
        return true
    }

    // MARK: Background reading (SPEC §3.5 steps 3-7)

    /// App start, sync, a glasses session: reads every document whose backoff has elapsed.
    func resume() {
        guard let env, env.vault.importReady, Self.enabled(env) else { return }
        let now = env.now()
        for doc in env.vault.documents where doc.status == .reading {
            if ImportBackoff.hasGivenUp(doc, now: now), doc.statusLine != ImportStatusLine.waitingForServer {
                _ = try? env.vault.updateDocument(id: doc.id) { $0.status = .failed; $0.statusLine = nil }
                continue
            }
            if ImportBackoff.isDue(doc, now: now) { enqueue(doc.scheduleSetId ?? doc.id) }
        }
        scheduleWake()
    }

    /// "Locked PDF · Unlock": true when the password opened it (the read starts at once).
    func unlockPDF(documentId: UUID, password: String) async -> Bool {
        guard let env, let doc = env.vault.document(id: documentId), doc.kind == .pdf,
              let data = cache[documentId] ?? env.docs.load(docId: documentId) else { return false }
        switch ImportPDF.unlock(data, password: password) {
        case .pdf(let unlocked)?:
            if doc.originalStored { _ = env.docs.store(unlocked, docId: documentId) }
            cache[documentId] = unlocked
        case .rendersOnly?:
            pdfPasswords[documentId] = password
        case nil:
            return false
        }
        guard (try? env.vault.updateDocument(id: documentId, { $0.status = .reading; $0.statusLine = nil; $0.attempts = 0
            $0.lastAttemptAt = nil })) != nil else { return false }
        enqueue(doc.scheduleSetId ?? documentId)
        return true
    }

    // MARK: Memory page actions (P2's `MemoryImportActions`; the integrator assigns them one to one)

    /// The local thumbnail JPEG (<= 3 KB), nil = the kind icon.
    func thumb(documentId: UUID) -> Data? {
        guard let vault = env?.vault, let id = vault.document(id: documentId)?.thumbId else { return nil }
        return vault.thumb(id: id)?.jpeg
    }

    /// The decrypted original, in memory only.
    func original(documentId: UUID) -> Data? {
        cache[documentId] ?? env?.docs.load(docId: documentId)
    }

    /// The read text (sealed spans already masked), nil when there is none.
    func text(documentId: UUID) -> String? {
        guard let text = env?.vault.documentText(docId: documentId), !text.isEmpty else { return nil }
        return text
    }

    /// "Re-read" / "Try again": true when the read was queued.
    func rereadNow(documentId: UUID) -> Bool {
        guard let env, env.vault.importReady, env.vault.document(id: documentId) != nil, restartRead(documentId) else { return false }
        enqueue(env.vault.document(id: documentId)?.scheduleSetId ?? documentId)
        return true
    }

    /// "Import now" on a feed link: fetches the feed once and imports a snapshot (same path as a re-read).
    func importFeedNow(documentId: UUID) -> Bool {
        guard let doc = env?.vault.document(id: documentId), doc.kind == .url || doc.kind == .ical else { return false }
        return rereadNow(documentId: documentId)
    }

    /// The set's "Re-read": every document it came from.
    func rereadSet(setId: UUID) -> Bool {
        guard let set = env?.vault.scheduleSnapshot.sets.first(where: { $0.id == setId }) else { return false }
        var any = false
        for id in set.documentIds where rereadNow(documentId: id) { any = true }
        return any
    }

    func deleteDocument(documentId: UUID, alsoDerived: Bool) -> Bool {
        guard let env else { return false }
        cache[documentId] = nil
        pdfPasswords[documentId] = nil
        timezones[documentId] = nil
        guard (try? env.vault.deleteDocument(id: documentId, alsoDerived: alsoDerived)) != nil else { return false }
        // The encrypted original too (the app's `onDocumentDeleted` hook does the same; deleting twice is harmless).
        env.docs.delete(docId: documentId)
        return true
    }

    private func restartRead(_ id: UUID) -> Bool {
        guard let env else { return false }
        return (try? env.vault.updateDocument(id: id) {
            $0.status = .reading
            $0.statusLine = nil
            $0.attempts = 0
            $0.lastAttemptAt = nil
        }) != nil
    }

    private func enqueue(_ key: UUID) {
        if !queue.contains(key) { queue.append(key) }
        guard !running else { return }
        running = true
        Task { @MainActor [weak self] in
            await self?.drainQueue()
        }
    }

    private func drainQueue() async {
        while !queue.isEmpty {
            let key = queue.removeFirst()
            await process(key: key)
        }
        running = false
        scheduleWake()
    }

    /// Sleeps until the earliest backoff ends (only while the app runs; `resume()` covers launches).
    private func scheduleWake() {
        wake?.cancel()
        guard let env else { return }
        let pending = env.vault.documents.filter { $0.status == .reading && $0.attempts > 0 }
        guard let next = pending.map(ImportBackoff.nextAttempt).min() else { return }
        let delay = max(1, next.timeIntervalSince(env.now()))
        wake = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(min(delay, 6 * 3600) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.resume()
        }
    }

    private struct Prepared {
        var parts: [ImportRequestPart] = []
        var ocrImages: [UUID: [CGImage]] = [:]
        var docText: [UUID: String] = [:]
        var hintImage: CGImage?
        var hintText = ""
        var readDocs: [MemoryDocument] = []
    }

    private func process(key: UUID) async {
        guard let env, env.vault.importReady, Self.enabled(env) else { return }
        let vault = env.vault
        let generation = vault.importGeneration
        let epoch = self.epoch
        let now = env.now()
        let docs = vault.documents.filter { ($0.scheduleSetId ?? $0.id) == key && $0.status == .reading }
            .sorted { $0.createdAt < $1.createdAt }
        guard !docs.isEmpty else { return }
        // A single document re-read after it produced no set is keyed by its own id: its set needs another id (the
        // document row and the set row share one store).
        let setKey = docs.contains { $0.id == key } ? UUID() : key
        let started = Date()
        var prepared = Prepared()
        for doc in docs {
            guard let data = cache[doc.id] ?? env.docs.load(docId: doc.id) else {
                _ = try? vault.updateDocument(id: doc.id) { $0.status = .failed; $0.originalStored = false }
                continue
            }
            guard current(generation, epoch), vault.document(id: doc.id) != nil else { continue }
            await prepare(doc, data: data, key: setKey, into: &prepared)
        }
        guard current(generation, epoch) else { return }
        prepared.readDocs = live(prepared.readDocs)
        guard !prepared.parts.isEmpty, !prepared.readDocs.isEmpty else {
            dropCache(docs)
            return
        }
        // 3. Fast hint on the first image or page.
        var hint = ImportHint.isTimetable(prepared.hintText)
        if !hint, let image = prepared.hintImage { hint = ImportHint.isTimetable(await ImportOCR.recognize(image, accurate: false)) }
        // 5. Accurate OCR concurrently, phone only (never sent).
        let images = prepared.ocrImages
        let ocrTask = Task { @MainActor () -> [UUID: String] in
            var out: [UUID: String] = [:]
            for (id, list) in images { out[id] = await ImportOCR.recognizeAll(list) }
            return out
        }
        // 4 + 6. Upload the read request(s) at once.
        guard let read = env.read else {
            ocrTask.cancel()
            backOff(prepared.readDocs, waitingForServer: true, code: "no_server")
            return
        }
        let timezone = timezones[prepared.readDocs.first?.id ?? key] ?? TimeZone.current.identifier
        let active = vault.scheduleSnapshot.activeSets
        let refs = ImportRequestBuilder.scheduleRefs(active.map { ($0, (vault.scheduleSnapshot.entries[$0.id] ?? []).map(\.title)) })
        let context = ImportRequestContext(jobId: key, origin: prepared.readDocs.first?.importOrigin ?? ImportOrigin.files,
                                           timezone: timezone, at: now, hintTimetable: hint,
                                           notes: ImportRequestBuilder.notes(from: vault.records))
        var results: [ImportReadResult] = []
        for batch in ImportRequestBuilder.batches(prepared.parts) {
            let body = ImportRequestBuilder.body(parts: batch, context: context, scheduleWire: refs.wire)
            do {
                let json = try await read(body)
                guard current(generation, epoch) else { ocrTask.cancel(); return }
                guard let result = ImportResponseParser.parse(json) else {
                    ocrTask.cancel()
                    backOff(live(prepared.readDocs), waitingForServer: false, code: "invalid_response")
                    return
                }
                results.append(result)
            } catch let error as ImportReadError {
                ocrTask.cancel()
                backOff(live(prepared.readDocs), waitingForServer: Self.routeMissing(error.code), code: error.code)
                return
            } catch {
                ocrTask.cancel()
                backOff(live(prepared.readDocs), waitingForServer: false, code: "transport")
                return
            }
            guard current(generation, epoch) else { ocrTask.cancel(); return }
        }
        let ocr = await ocrTask.value
        // Review fix: a Forget everything, Delete or Undo while the read ran: nothing of the deleted documents is
        // written (the vault also refuses facts and sets that name a document it no longer holds).
        guard current(generation, epoch) else { return }
        let readDocs = live(prepared.readDocs)
        guard !readDocs.isEmpty else {
            dropCache(docs)
            return
        }
        await apply(results, docs: readDocs, ocr: ocr, docText: prepared.docText, key: setKey, refs: refs.refs,
                    timezone: timezone, started: started, generation: generation, epoch: epoch)
        dropCache(docs)
    }

    /// Turns one document into request parts (or finishes it locally: iCal, sign-in pages, locked PDFs).
    private func prepare(_ doc: MemoryDocument, data: Data, key: UUID, into p: inout Prepared) async {
        guard let env else { return }
        let vault = env.vault
        switch doc.kind {
        case .image:
            // Decode and re-encode off the main actor (a glasses session may be running).
            let (upload, ocrImage) = await Task.detached(priority: .utility) { () -> (Data?, CGImage?) in
                (ImportImaging.uploadJPEG(data), ImportImaging.cgImage(data, maxPixels: ImportImaging.ocrMaxPixels))
            }.value
            guard let upload, let ocrImage else {
                _ = try? vault.updateDocument(id: doc.id) { $0.status = .unreadable }
                return
            }
            p.parts.append(.image(base64: upload.base64EncodedString()))
            p.ocrImages[doc.id, default: []].append(ocrImage)
            if p.hintImage == nil { p.hintImage = ocrImage }
            p.readDocs.append(doc)
        case .pdf:
            await preparePDF(doc, data: data, into: &p)
        case .text:
            let text = String(decoding: data, as: UTF8.self)
            p.parts.append(.textPart(text, title: Self.placeholderTitles.contains(doc.title) ? nil : doc.title))
            p.docText[doc.id] = text
            p.hintText += "\n" + text
            p.readDocs.append(doc)
        case .url:
            await prepareURL(doc, data: data, key: key, into: &p)
        case .ical:
            importCalendar(doc, text: String(decoding: data, as: UTF8.self), key: key)
        case .unknown:
            _ = try? vault.updateDocument(id: doc.id) { $0.status = .unreadable }
        }
    }

    private func preparePDF(_ doc: MemoryDocument, data: Data, into p: inout Prepared) async {
        guard let env else { return }
        // Review fix: parsing, page renders and JPEG encodes run off the main actor (a long PDF would otherwise block
        // the UI and the glasses session), one page at a time.
        let password = pdfPasswords[doc.id]
        let result = await Task.detached(priority: .utility) { ImportPDF.prepare(data, password: password) }.value
        switch result {
        case .unreadable:
            _ = try? env.vault.updateDocument(id: doc.id) { $0.status = .unreadable }
            return
        case .locked:
            _ = try? env.vault.updateDocument(id: doc.id) { $0.status = .locked; $0.statusLine = ImportStatusLine.locked }
            return
        case .ready(let pdf):
            if pdf.sendRaw {
                p.parts.append(.pdf(base64: data.base64EncodedString(), pages: pdf.pageCount))
            } else {
                for jpeg in pdf.pageJPEGs { p.parts.append(.image(base64: jpeg.base64EncodedString())) }
                if !pdf.text.isEmpty { p.parts.append(.textPart(pdf.text, title: nil)) }
            }
            if pdf.text.isEmpty {
                p.ocrImages[doc.id] = pdf.ocrRenders
                if p.hintImage == nil { p.hintImage = pdf.ocrRenders.first }
            } else {
                p.docText[doc.id] = pdf.text
                p.hintText += "\n" + pdf.text
            }
            p.readDocs.append(doc)
        }
    }

    private func prepareURL(_ doc: MemoryDocument, data: Data, key: UUID, into p: inout Prepared) async {
        guard let env else { return }
        let payload = (try? JSONDecoder().decode(URLPayload.self, from: data)) ?? URLPayload(url: doc.url, title: nil, text: nil)
        if let text = payload.text, !text.isEmpty {
            if ImportLoginDetector.needsSignIn(title: payload.title, text: text, hasPassword: payload.hasPassword ?? false) {
                markSignIn(doc)
                return
            }
            p.parts.append(.textPart(text, title: payload.title))
            p.docText[doc.id] = text
            p.hintText += "\n" + text
            p.readDocs.append(doc)
            return
        }
        guard let link = payload.url, ImportInputOrder.isFetchable(link), let url = ImportInputOrder.feedURL(link) else {
            _ = try? env.vault.updateDocument(id: doc.id) { $0.status = .unreadable }
            return
        }
        let started = Date()
        do {
            let fetched = try await ImportWebText.fetch(url)
            guard env.vault.importReady, env.vault.document(id: doc.id) != nil else { return }
            env.log("memory_import_fetch", ["ok": true, "bytes": .int(fetched.data.count), "calendar": .bool(fetched.isCalendar),
                                            "ms": .int(Int(Date().timeIntervalSince(started) * 1000))])
            if fetched.isCalendar || ImportInputOrder.isFeed(link) {
                importCalendar(doc, text: String(decoding: fetched.data, as: UTF8.self), key: key)
                return
            }
            let page = ImportWebText.pageText(fetched.data)
            if ImportLoginDetector.needsSignIn(title: page.title, text: page.text, hasPassword: page.hasPassword) {
                markSignIn(doc)
                return
            }
            guard !page.text.isEmpty else {
                _ = try? env.vault.updateDocument(id: doc.id) { $0.status = .unreadable }
                return
            }
            p.parts.append(.textPart(page.text, title: page.title))
            p.docText[doc.id] = page.text
            p.hintText += "\n" + page.text
            p.readDocs.append(doc)
        } catch {
            env.log("memory_import_fetch", ["ok": false, "code": .string(String(describing: error)),
                                            "ms": .int(Int(Date().timeIntervalSince(started) * 1000))])
            backOff(live([doc]), waitingForServer: false, code: "fetch")
        }
    }

    private func markSignIn(_ doc: MemoryDocument) {
        _ = try? env?.vault.updateDocument(id: doc.id) { $0.status = .needsSignIn; $0.statusLine = ImportStatusLine.needsSignIn }
        env?.log("memory_import_read", ["ok": false, "code": "needs_sign_in"])
    }

    /// `.ics` files and feed snapshots: parsed here, no model, never sent (SPEC §3.4).
    private func importCalendar(_ doc: MemoryDocument, text: String, key: UUID) {
        guard let env, env.vault.importReady, env.vault.document(id: doc.id) != nil else { return }
        let vault = env.vault
        let now = env.now()
        let tz = timezones[doc.id] ?? TimeZone.current.identifier
        guard let parsed = ICalParser.importSet(text: text, setId: key, documentId: doc.id, origin: ImportOrigin.ical,
                                                defaultTimezone: tz, importedAt: now) else {
            _ = try? vault.updateDocument(id: doc.id) { $0.status = .unreadable; $0.scheduleSetId = nil }
            return
        }
        let incoming = ImportScheduleIncoming(set: parsed.set, entries: parsed.entries, jobSetId: key, replacesSetId: nil,
                                              weeklyPattern: true, importedAt: now)
        var partial = false
        var landed = key
        do {
            landed = try write(env.applySchedule(vault.scheduleSnapshot, incoming), documentId: doc.id, fallback: key)
        } catch {
            partial = true
        }
        env.linkNotes?(landed)
        env.onScheduleChanged?()
        _ = try? vault.updateDocument(id: doc.id) { d in
            d.status = partial ? .partial : .done
            d.statusLine = partial ? ImportStatusLine.someNotRead : nil
            d.kindGuess = "timetable"
            d.scheduleSetId = partial ? nil : landed
            if Self.placeholderTitles.contains(d.title) || d.title.contains(".") { d.title = parsed.set.label }
            d.lastAttemptAt = now
        }
        env.log("memory_import_read", ["ok": true, "via": "ical", "entries": .int(parsed.entries.count),
                                       "all_day": .int(parsed.skippedAllDay), "unsupported": .int(parsed.unsupportedRules)])
    }

    /// Writes what the merge returned; answers the set the document's entries landed in (the job's own set, or an
    /// older set that took them per weekday).
    private func write(_ write: ImportScheduleWrite, documentId: UUID, fallback: UUID) throws -> UUID {
        guard let vault = env?.vault else { return fallback }
        // Sets leaving `active` first, so the 20-active / 600-entry caps count the new state.
        let ordered = write.sets.filter { $0.status != .active } + write.sets.filter { $0.status == .active }
        for set in ordered {
            if let entries = write.entries[set.id] {
                try vault.saveSchedule(set, entries: entries)
            } else {
                try vault.saveScheduleSet(set)
            }
        }
        return write.sets.first { $0.status == .active && $0.documentIds.contains(documentId) }?.id ?? fallback
    }

    /// One failed read: attempts + 1, the backoff decides the next try; 14 days -> `failed` (not after a 404).
    private func backOff(_ docs: [MemoryDocument], waitingForServer: Bool, code: String) {
        guard let env else { return }
        let now = env.now()
        for doc in docs {
            _ = try? env.vault.updateDocument(id: doc.id) { d in
                d.attempts += 1
                d.lastAttemptAt = now
                d.statusLine = waitingForServer ? ImportStatusLine.waitingForServer : nil
                if !waitingForServer, ImportBackoff.hasGivenUp(d, now: now) {
                    d.status = .failed
                    d.statusLine = nil
                }
            }
        }
        env.log("memory_import_read", ["ok": false, "code": .string(code), "docs": .int(docs.count)])
        scheduleWake()
    }

    // MARK: Apply (SPEC §3.5 step 7, §4.5)

    private func apply(_ results: [ImportReadResult], docs allDocs: [MemoryDocument], ocr: [UUID: String],
                       docText: [UUID: String], key: UUID, refs: [ImportScheduleRef], timezone: String, started: Date,
                       generation: Int, epoch: Int) async {
        guard let env, current(generation, epoch), !live(allDocs).isEmpty else { return }
        var docs = live(allDocs)
        let vault = env.vault
        let now = env.now()
        let textOf: (MemoryDocument) -> String = { [ocr[$0.id], docText[$0.id]].compactMap { $0 }.joined(separator: "\n") }
        let ocrAll = docs.map(textOf).joined(separator: "\n")
        // Facts: grounded in the phone's text at 0.8, numbers exact; saved silently as `.autoLearned`.
        var seen = Set<String>()
        let facts = results.flatMap(\.facts).filter { seen.insert(MemoryConflicts.normalisedKey($0.text)).inserted }
        let accepted = MemoryImportGuards.acceptFacts(facts, sources: [ocrAll])
        // Review fix: each fact belongs to the document whose text grounds it; a fact no single document grounds is
        // linked to every document of the job (deleted only with the last of them).
        var factIdsByDoc: [UUID: [UUID]] = [:]
        var factCount = 0
        for fact in accepted.prefix(MemoryDocument.maxFactIds) {
            // Every save may suspend: re-check the wipe and the documents each time.
            guard current(generation, epoch) else { return }
            docs = live(docs)
            guard let first = docs.first else { return }
            let owners = MemoryImportGuards.factOwners(fact, documents: docs.map { ($0.id, textOf($0)) })
            let candidates = owners.count >= 2 ? owners : docs.map(\.id)
            let primary = owners.count == 1 ? owners[0] : (candidates.first ?? first.id)
            let linked: [UUID]? = owners.count == 1 || candidates.count < 2 ? nil : candidates
            var request = MemorySaveRequest(text: fact.text, kindHint: Self.kind(fact.kind), source: .autoLearned, surface: .phone)
            // Round-2 review fix: an import never replaces a note. A `replaces_text` hint used to take the vault's
            // change branch, hiding the wearer's own note; document Undo / Delete never brought it back and the next
            // forget commit deleted it. A conflicting imported fact is now saved beside the old note (commitAsNew).
            request.signalsChange = false
            var savedId: UUID?
            switch await vault.saveImported(request, importOrigin: first.importOrigin, documentId: primary,
                                            linkedDocumentIds: linked) {
            case .saved(let record, _): savedId = record.id
            case .needsUpdateConfirmation(let proposed, _):
                guard current(generation, epoch), vault.documentsLive(proposed.linkedDocumentIds) else { break }
                if case .saved(let record, _) = await vault.commitAsNew(proposed) { savedId = record.id }
            case .duplicate, .refused: break
            }
            if let id = savedId {
                factCount += 1
                for doc in linked ?? [primary] { factIdsByDoc[doc, default: []].append(id) }
            }
        }
        guard current(generation, epoch) else { return }
        docs = live(docs)
        guard let first = docs.first else { return }
        // Schedule: guards per read, union of the job's reads, then the merge seam.
        var kept: [ScheduleEntry] = []
        var dropped = 0, total = 0
        var scheduleSaved = false
        var landedSetId = key
        var partial = false
        let reads = results.compactMap(\.schedule)
        if var meta = reads.first {
            for read in reads {
                let outcome = MemoryImportGuards.accept(read.entries, ocrText: ocrAll)
                kept = ImportScheduleFallback.unionEntries(kept, outcome.kept)
                dropped += outcome.dropped
                total += outcome.total
            }
            meta.truncated = reads.contains(where: \.truncated)
            meta.hasParallel = reads.contains(where: \.hasParallel)
            meta.weeklyPattern = reads.allSatisfy(\.weeklyPattern)
            if !kept.isEmpty {
                var built = ImportScheduleBuilder.set(from: meta, kept: kept, setId: key, documentId: first.id,
                                                      origin: first.importOrigin, requestTimezone: timezone, importedAt: now)
                built.set.documentIds = live(docs).map(\.id)
                let replaces = meta.replacesRef.flatMap { ref in refs.first { $0.ref == ref }?.setId }
                let incoming = ImportScheduleIncoming(set: built.set, entries: built.entries, jobSetId: key, replacesSetId: replaces,
                                                      weeklyPattern: meta.weeklyPattern, importedAt: now)
                do {
                    landedSetId = try write(env.applySchedule(vault.scheduleSnapshot, incoming), documentId: first.id, fallback: key)
                    scheduleSaved = true
                } catch {
                    partial = true
                }
                env.linkNotes?(landedSetId)
                env.onScheduleChanged?()
            }
            if meta.truncated { partial = true }
        }
        let tooManyDropped = total > 0 && Double(dropped) / Double(total) > MemoryImportGuards.maxDropRate
        if tooManyDropped { partial = true }
        let doc0 = results.first?.document
        let quality = results.map(\.document.quality).contains("unreadable") && results.count == 1 ? "unreadable"
            : (results.map(\.document.quality).contains("partial") ? "partial" : "ok")
        let unreadable = MemoryImportGuards.isUnreadable(quality: quality, ocrText: ocrAll, facts: factCount, entries: kept.count)
        if quality == "partial" { partial = true }
        for doc in live(docs) {
            let text = [ocr[doc.id], docText[doc.id]].compactMap { $0 }.joined(separator: "\n")
            if !text.isEmpty { try? vault.saveDocumentText(docId: doc.id, text: text) }
            _ = try? vault.updateDocument(id: doc.id) { d in
                if let title = doc0?.title, !title.isEmpty, Self.placeholderTitles.contains(d.title) || d.title.contains(".") {
                    d.title = title
                }
                d.kindGuess = doc0?.kindGuess ?? d.kindGuess
                d.summary = doc0?.summary ?? d.summary
                // Step 6: a read that dropped > 30 % of entries or hit the reader cap is Partial, so the Memory page
                // (which renders by status) shows "Some classes couldn't be read · Re-read", not "Timetable · N classes".
                let someNotRead = !unreadable && (tooManyDropped || meta(reads)?.truncated == true)
                d.status = unreadable ? .unreadable : (partial || someNotRead ? .partial : .done)
                d.statusLine = someNotRead ? ImportStatusLine.someNotRead : nil
                d.factIds = Array((factIdsByDoc[doc.id] ?? []).prefix(MemoryDocument.maxFactIds))
                d.scheduleSetId = scheduleSaved ? landedSetId : nil
                d.lastAttemptAt = now
            }
            if unreadable, doc.importOrigin == ImportOrigin.glasses { env.onUnreadableGlassesPhoto?(doc.id) }
        }
        env.log("memory_import_read", [
            "ok": true, "docs": .int(docs.count), "requests": .int(results.count), "facts": .int(factCount),
            "entries": .int(kept.count), "dropped": .int(dropped), "partial": .bool(partial), "unreadable": .bool(unreadable),
            "ms": .int(Int(Date().timeIntervalSince(started) * 1000)),
        ])
    }

    private func meta(_ reads: [ImportReadSchedule]) -> ImportReadSchedule? {
        guard var first = reads.first else { return nil }
        first.truncated = reads.contains(where: \.truncated)
        return first
    }

    private func dropCache(_ docs: [MemoryDocument]) {
        for doc in docs {
            cache[doc.id] = nil
            timezones[doc.id] = nil
        }
    }

    // MARK: Helpers

    /// What a web item's original holds (the page text the extension preprocessed, or only the link).
    struct URLPayload: Codable {
        var url: String?
        var title: String?
        var text: String?
        var hasPassword: Bool? = nil
    }

    /// The bytes the document's hash and original are made of.
    static func originalBytes(_ item: ImportJobItem) -> Data? {
        switch item.kind {
        case .image, .pdf, .ical:
            if let data = item.data { return data }
            if let url = item.fileURL { return try? Data(contentsOf: url, options: .mappedIfSafe) }
            if item.kind == .ical, let text = item.text { return Data(text.utf8) }
            return nil
        case .text:
            if let text = item.text { return Data(String(text.prefix(MemoryLimits.docTextChars)).utf8) }
            if let data = item.data { return data }
            if let url = item.fileURL { return try? Data(contentsOf: url) }
            return nil
        case .url:
            // Step 6: a Safari page the extension preprocessed with a password field travels as the sign-in UTI
            // (`ImportJobItem` has no `hasPassword` field).
            let payload = URLPayload(url: item.url, title: item.name, text: item.text.map { String($0.prefix(MemoryLimits.docTextChars)) },
                                     hasPassword: item.uti == InboxFormat.webPageSignInUTI ? true : nil)
            guard payload.url != nil || payload.text != nil else { return nil }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try? encoder.encode(payload)
        case .unknown:
            return nil
        }
    }

    static func origin(for item: ImportJobItem, job: ImportJob) -> String {
        switch item.kind {
        case .ical: return ImportOrigin.ical
        case .url: return ImportInputOrder.isFeed(item.url) ? ImportOrigin.ical : ImportOrigin.web
        default: return job.origin
        }
    }

    static func placeholderTitle(_ item: ImportJobItem, origin: String) -> String {
        if let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return String(name.prefix(MemoryDocument.titleChars))
        }
        switch item.kind {
        case .image: return origin == ImportOrigin.glasses ? "Glasses photo" : "Photo"
        case .pdf: return "PDF"
        case .text: return "Text"
        case .url: return "Web page"
        case .ical: return "Calendar file"
        case .unknown: return "Text"
        }
    }

    static func mime(_ item: ImportJobItem) -> String? {
        switch item.kind {
        case .pdf: return "application/pdf"
        case .image: return item.uti.contains("png") ? "image/png" : (item.uti.contains("heic") ? "image/heic" : "image/jpeg")
        case .text: return "text/plain"
        case .ical: return "text/calendar"
        case .url: return "text/uri-list"
        case .unknown: return nil
        }
    }

    static func thumbnail(_ kind: DocKind, data: Data) -> Data? {
        switch kind {
        case .image: return ImportImaging.thumbnail(data)
        case .pdf: return ImportPDF.firstPageImage(data).flatMap(ImportImaging.thumbnail)
        default: return nil
        }
    }

    static func kind(_ wire: String) -> MemoryKind {
        switch wire {
        case "preference": return .preference
        default: return .fact
        }
    }
}
