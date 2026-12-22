// Wave 2 capture C8 (docs/wave2/capture-design.md §2.3-§2.9 and §3 with its Critique B1, B4, M7, M11-M14, M16 and M17; the
// build plan's C8): the capture run, HOSTED, on the REAL ConversationController, ToolRouter and LensController (R2BHarness:
// the Debug stand-in display, no DAT, no glasses), with pumpLensEvents carrying the lens's events as AppModel does.
//
// Fakes only, and only where the phone would leave the app: a synthetic still drawn in memory (the glasses camera), a reader
// answering synthetic import JSON in the shape ImportResponseParser reads (the server), a writer that records its writes
// and removes (EventKit: nothing reaches Calendar or Reminders, nothing asks for access), an in-memory inbox (the real
// CaptureInbox with no folder), and a vault note save and Undo that record. Nothing here reaches the network, EventKit,
// Reminders, a notification or the camera, or asks for a permission; the photo is never written anywhere.
//
// In this build only startCapture(_:origin:), called from these tests (and the problem card's Retry), starts a capture: no
// phrase, tool or button does (C10, C11). Synthetic titles and places only. Nothing here is hardware-verified.

import CoreGraphics
import SwiftUI
import XCTest
@testable import AsterPocket

// MARK: - Fakes

/// The glasses camera: one synthetic still, drawn in memory. `hold` keeps it in its camera stage; a cancel stops it.
@MainActor
private final class StillCamera {
    var hold = false
    var now: () -> Double = { 0 }
    /// The conversation's clock at each still asked for.
    private(set) var takes: [Double] = []
    private(set) var cancelled = 0

    func take() async throws -> CapturedStill {
        takes.append(now())
        while hold {
            do { try await Task.sleep(nanoseconds: 20_000_000) } catch {
                cancelled += 1
                throw error
            }
        }
        if Task.isCancelled {
            cancelled += 1
            throw CancellationError()
        }
        return Self.still()
    }

    /// A 64×48 grey frame (the frame-fallback shape), RAM only.
    static func still() -> CapturedStill {
        let context = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.setFillColor(CGColor(gray: 0.6, alpha: 1))
        context?.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        return CapturedStill(source: .frame, jpeg: nil, image: context?.makeImage(), streamingMs: nil, totalMs: 12)
    }
}

/// The server's reader (the live import route): a synthetic answer. `hold` keeps the read going.
@MainActor
private final class ImportReader {
    var answer: JSONValue = [:]
    var hold = false
    var error: Error?
    private(set) var reads: [(bytes: Int, mime: String)] = []

    func read(_ imageBase64: String, _ mime: String, _ job: UUID, _ at: Date) async throws -> JSONValue {
        reads.append((imageBase64.count, mime))
        while hold { try await Task.sleep(nanoseconds: 20_000_000) }
        if let error { throw error }
        return answer
    }
}

/// EventKit as the run sees it: records every write and remove; the access, the lock and the look-up are flags.
@MainActor
private final class RecordingWriter: CaptureWriting {
    var accessNow: [CaptureWant: CalendarAccess] = [.calendar: .full, .reminder: .full]
    /// What a request turns `.undetermined` into; nil = it asks nothing (Aster in the background, the phone locked).
    var grantOnRequest: CalendarAccess?
    /// The phone is locked: a write is the "Adds when you unlock" deferral.
    var locked = false
    /// Locked, EventKit still took the save (and gave an identifier) but could not read it back.
    var saveWhileLocked = false
    /// Unlocked, EventKit took the save but it was not found again (the writer's not_found).
    var notFound = false
    /// Unlocked, the save failed with this code (nothing went in).
    var failCode: String?
    private(set) var writes: [CaptureWritePlan] = []
    private(set) var removes: [CaptureWriteRef] = []
    private(set) var requests: [CaptureWant] = []
    private(set) var finds: [String] = []
    /// What is in his calendar now, by identifier.
    private(set) var stored: [String] = []
    /// Called inside each write, with the writes so far (a wipe or an Undo landing while it runs).
    var onWrite: ((Int) -> Void)?
    /// The iOS prompt stays up while this is true (the c9 fix-up: an ask in flight).
    var holdRequests = false
    private var seq = 0

    func access(_ want: CaptureWant) -> CalendarAccess { accessNow[want] ?? .undetermined }

    func requestAccess(_ want: CaptureWant) async -> CalendarAccess {
        requests.append(want)
        while holdRequests { try? await Task.sleep(nanoseconds: 20_000_000) }
        if access(want) == .undetermined, let grant = grantOnRequest { accessNow[want] = grant }
        return access(want)
    }

    func write(_ plan: CaptureWritePlan) async -> CaptureWriteOutcome {
        guard CaptureWriteRules.mayWrite(plan.want, access: access(plan.want)) else { return .notAllowed(access(plan.want)) }
        writes.append(plan)
        onWrite?(writes.count)
        seq += 1
        let id = "ek-\(seq)"
        if locked {
            guard saveWhileLocked else { return .deferred(identifier: nil) }
            stored.append(id)
            return .deferred(identifier: id)
        }
        if let failCode { return .failed(code: failCode) }
        stored.append(id)
        if notFound { return .failed(code: "not_found") }
        return .written(CaptureWriteRef(want: plan.want, identifier: id, verified: true))
    }

    func remove(_ ref: CaptureWriteRef) async -> CaptureRemoveOutcome {
        removes.append(ref)
        stored.removeAll { $0 == ref.identifier }
        return .removed
    }

    func target(_ want: CaptureWant) -> CaptureTarget? { nil }

    func find(_ want: CaptureWant, identifier: String) -> CaptureWriteRef? {
        finds.append(identifier)
        guard !locked, stored.contains(identifier) else { return nil }
        return CaptureWriteRef(want: want, identifier: identifier, verified: true)
    }
}

/// A vault for the memory's own Undo (the vault path's engine): saves commit; Undo is recorded.
@MainActor
private final class UndoVault: MemoryVaultAccess {
    var state: MemoryVaultState = .ready
    var records: [MemoryRecord] = []
    var persons: [MemoryPerson] = []
    var ids = MemoryShortIds()
    private(set) var undone: [UUID] = []

    func record(id: UUID) -> MemoryRecord? { records.first { $0.id == id } }
    func record(alias: String) -> MemoryRecord? { ids.id(for: alias).flatMap(record(id:)) }
    func alias(for id: UUID) -> String { ids.alias(for: id) }
    func recall(_ query: MemoryRecallQuery) -> MemoryRecallResult { MemoryRecallResult() }
    func pinned() -> [MemoryRecord] { [] }
    func lensItem(_ record: MemoryRecord) -> MemoryItem { MemoryItem(id: alias(for: record.id), fact: record.text, savedAt: nil) }
    func save(_ request: MemorySaveRequest) async -> MemorySaveOutcome {
        let r = CaptureRig.record(request.text, source: request.source)
        records.append(r)
        return .saved(r, replaced: nil)
    }
    func confirmUpdate(proposed: MemoryRecord, replacing existingId: UUID) async -> MemorySaveOutcome { .saved(proposed, replaced: nil) }
    func commitAsNew(_ proposed: MemoryRecord) async -> MemorySaveOutcome { .saved(proposed, replaced: nil) }
    func undoSave(id: UUID) async -> Bool {
        undone.append(id)
        return true
    }
    func forget(id: UUID) -> MemoryPendingForget? { nil }
    func undoForget(_ token: UUID) -> Bool { false }
    func commitPendingForgets(undoWindow: Double) async {}
    func noteUse(ids: [UUID], conversationId: UUID?) {}
}

/// The inbox's clock: the wall clock, `ahead` seconds on (the c9 fix-up: an item's 24 h in a test).
private final class InboxClock {
    var ahead: TimeInterval = 0
}

/// The harness and the fakes, wired as AppModel+Capture wires the services (Add from camera on, in these tests only).
@MainActor
private final class CaptureRig {
    static let zone = TimeZone(identifier: "Europe/London")!

    let h: R2BHarness
    let camera = StillCamera()
    let reader = ImportReader()
    let writer = RecordingWriter()
    let inbox: CaptureInbox
    let inboxClock: InboxClock
    let history: HistoryStore
    var settings = CaptureSettings(on: true, askFirst: .whenUnsure, alert: .hourBefore, reader: .auto, uses24h: true, zone: zone)
    /// The vault notes saved, and their ids (Undo's).
    private(set) var notes: [String] = []
    private(set) var noteIds: [UUID] = []
    private(set) var undone: [UUID] = []
    private(set) var notices: [CaptureWant] = []
    /// At the vault note: the lens's capture card stage and how many events had been sent (the order of the outcomes).
    private(set) var cardAtNote: CaptureCard.Stage?
    private(set) var sentAtNote: Int?
    private var turn = 1

    /// `quickStub`: the route the harness's API answers through (the responsive landing's tests hold the quick searches).
    private init(quickStub: URLProtocol.Type?) {
        h = R2BHarness(quickStub: quickStub)
        let clock = InboxClock()
        inboxClock = clock
        inbox = CaptureInbox(directory: nil, masterKey: { Data(repeating: 7, count: 32) }, log: h.log,
                             now: { Date().addingTimeInterval(clock.ahead) })
        history = HistoryStore(directory: h.dir.appendingPathComponent("history", isDirectory: true))
    }

    static func make(quickStub: URLProtocol.Type? = nil) async -> CaptureRig {
        // C11: the session's tools are a global (SessionToolCatalog): every capture test starts with today's (no capture_event).
        SessionToolCatalog.shared.record([])
        let rig = CaptureRig(quickStub: quickStub)
        await rig.setUp()
        return rig
    }

    private func setUp() async {
        h.lens.textLogDirectory = h.dir.appendingPathComponent("lens-text", isDirectory: true)
        h.lens.textLogMasterKey = { Data(repeating: 3, count: 32) }
        h.lens.textLogExportDirectory = h.dir
        await h.start()
        h.pumpLensEvents()
        let c = h.conversation
        c.enforceFrameClock = false
        c.options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1)
        c.lookRouteAllowed = { _ in true }
        var x = c.experience
        x.glassesCamera = true
        x.flagGlassesCamera = true
        x.memoryEnabled = true
        c.experience = x
        c.addOns.cameraPermission = { .granted }
        _ = history.begin()
        c.history = history
        camera.now = { [unowned c] in c.now }
        wire(c.addOns.capture)
        said("Aster, add this poster to my calendar")
    }

    /// The services on a CaptureState, as AppModel+Capture's wireCapture hands them over.
    private func wire(_ capture: CaptureState) {
        capture.takeStill = { [unowned self] in try await self.camera.take() }
        capture.read = { [unowned self] image, mime, job, at in try await self.reader.read(image, mime, job, at) }
        capture.writer = writer
        capture.inbox = inbox
        capture.saveNote = { [unowned self] text, _ in
            self.cardAtNote = self.card?.stage
            self.sentAtNote = self.h.sent.count
            let record = Self.record(text, source: .lensSave)
            self.notes.append(text)
            self.noteIds.append(record.id)
            return .saved(record, replaced: nil)
        }
        capture.undoNote = { [unowned self] id in
            self.undone.append(id)
            return true
        }
        capture.postNotice = { [unowned self] want in self.notices.append(want) }
        capture.settings = { [unowned self] in self.settings }
    }

    /// A relaunch as the capture sees it: nothing of the run in RAM (a fresh CaptureState, wired as at launch), a new
    /// conversation, and `inbox` (a new one over the same sealed file).
    func relaunch(inbox: CaptureInbox) {
        let fresh = CaptureState()
        wire(fresh)
        fresh.inbox = inbox
        fresh.conversationEpoch = capture.conversationEpoch + 1
        h.conversation.addOns.capture = fresh
    }

    func cleanUp() {
        for run in [capture.queued, capture.run, capture.outgoing].compactMap({ $0 }) { run.cancelTasks() }
        camera.hold = false
        reader.hold = false
        SessionToolCatalog.shared.record([])
        h.cleanUp()
    }

    var capture: CaptureState { h.conversation.addOns.capture }

    /// The wearer's addressed turn, as the transcript left it.
    func said(_ text: String) {
        let item = "item_\(turn)"
        h.wearerSaid(text, item: item)
        h.conversation.turnSpeechItemId = item
        h.conversation.turnAddressedByPolicy = true
    }

    /// His next turn (a new claim).
    func nextTurn(_ text: String = "Aster, add that flyer to my calendar") {
        turn += 1
        h.conversation.wearerTurnCount += 1
        said(text)
    }

    /// "Add this poster to my calendar", as C10's voice path will start it.
    func start(_ want: CaptureWant = .calendar, day: String? = nil, time: String? = nil) {
        h.conversation.startCapture(CaptureIntent(want: want, referent: .physical, dayWords: day, timeWords: time, form: "add_to"),
                                    origin: .voice)
    }

    var today: LocalDay { CaptureClock.wall(Date(), zone: Self.zone).day }

    /// A poster the live import route read: one dated entry, ten days ahead by default, the year printed. `timePrinted`
    /// false: the reader did not see the time printed, so it is marked "?" (the run asks for a pinch).
    func poster(title: String = "Northbridge Hackathon", inDays days: Int = 10, start: String = "10:00", end: String = "18:00",
                timePrinted: Bool = true, place: String? = "Shoreditch Town Hall") -> JSONValue {
        let day = today.adding(days: days)
        var entry: [String: JSONValue] = [
            "start": .string(start), "end": .string(end), "title": .string(title), "dates": [.string(day.iso)],
            "time_printed": .bool(timePrinted), "agreement": "both",
            "evidence": .string("\(day.day) \(CaptureClock.monthNames[day.month - 1]) \(day.year) \(start)-\(end)"),
        ]
        if let place { entry["location"] = .string(place) }
        return ["document": ["title": .string(title), "kind_guess": "poster", "quality": "ok"], "facts": [],
                "schedule": ["label": "Poster", "kind": "other", "entries": [.object(entry)]]]
    }

    /// Two dated entries on one poster (the pick card): ten and twelve days ahead, the time printed.
    func twoEvents() -> JSONValue {
        func entry(_ title: String, _ days: Int) -> JSONValue {
            let day = today.adding(days: days)
            return ["start": "10:00", "end": "18:00", "title": .string(title), "dates": [.string(day.iso)],
                    "time_printed": .bool(true), "agreement": "both",
                    "evidence": .string("\(day.day) \(CaptureClock.monthNames[day.month - 1]) \(day.year) 10:00-18:00")]
        }
        return ["document": ["title": "Festival", "kind_guess": "other", "quality": "ok"], "facts": [],
                "schedule": ["label": "Poster", "kind": "other",
                             "entries": [entry("Northbridge Hackathon", 10), entry("Riverside Book Fair", 12)]]]
    }

    /// The capture card on the lens now, if any.
    var card: CaptureCard? {
        guard case .capture(let card)? = h.lens.mirror?.frame.content else { return nil }
        return card
    }

    var cardId: String? { h.lens.mirror?.frame.id }

    /// The problem card on the lens now: its fact and way out.
    var problem: (fact: String, wayOut: String)? {
        guard case .problem(_, let fact, let wayOut)? = h.lens.mirror?.frame.content else { return nil }
        return (fact, wayOut)
    }

    /// The phone lines asked for (the exact words in each create's instructions).
    var lines: [String] { h.creates.compactMap { h.instructions($0) } }

    func said(line: String) -> Bool { lines.contains { $0.contains(line) } }

    private var answered = 0

    /// The server answers each phone line created so far (its response created, then done, tagged as the router tagged it),
    /// so r2's create gate lets the next one go.
    func answerLines() {
        let creates = h.creates
        while answered < creates.count {
            var metadata: [String: String] = [:]
            if case .responseCreateBody(let body) = creates[answered], let tag = body["metadata"]?[ScriptedLine.metadataKey]?.stringValue {
                metadata[ScriptedLine.metadataKey] = tag
            }
            answered += 1
            let id = "resp_line_\(answered)"
            h.server(.responseCreated(responseId: id, metadata: metadata))
            h.server(.responseDone(responseId: id, status: "completed", functionCalls: []))
        }
    }

    func output(_ callId: String) -> String? {
        h.sent.compactMap { event -> String? in
            if case .functionCallOutput(let id, let output) = event, id == callId { return output }
            return nil
        }.last
    }

    func lastDone() -> String? { h.records("capture_done").last?.data["outcome"]?.stringValue }

    static func record(_ text: String, source: MemorySource) -> MemoryRecord {
        let now = Date()
        return MemoryRecord(id: UUID(), kind: .fact, text: text, subject: nil, sealedSpans: [], isPrivate: false, pinned: false,
                            personId: nil, place: nil, createdAt: now, updatedAt: now, dateUnknown: false, timeZone: "UTC",
                            expiresAt: nil, source: source, consentSurface: .lens, version: 1)
    }
}

// MARK: - Tests

@MainActor
final class CaptureHostTests: XCTestCase {
    // MARK: Ask or add (CAP-1)

    /// CAP-1's default: one clear, dated, upcoming event with the lens up goes in at once. The Added card with Undo is the
    /// confirmation, then the vault note, the framed, title-free note to the model (no response) and the History card, in that
    /// order; nothing is spoken (the lens carries it). The model was told at the claim, title-free (M17).
    func testSureEventAddsAtOnceWithUndoAndNoLine() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.history.current?.cards.contains { $0.kind == "capture" } == true }
        XCTAssertEqual(rig.card?.stage, .added)
        XCTAssertEqual(rig.h.lens.mirror?.frame.rail?.primary, .done)
        XCTAssertEqual(rig.h.lens.mirror?.frame.rail?.secondary, .undo, "with Undo")
        XCTAssertEqual(rig.writer.writes.count, 1)
        XCTAssertEqual(rig.writer.stored, ["ek-1"])
        XCTAssertEqual(rig.writer.writes.first?.title, "Northbridge Hackathon")
        XCTAssertEqual(rig.writer.writes.first?.want, .calendar)
        // The order: the Added card was up when the vault note was saved, and the model's note followed it.
        XCTAssertEqual(rig.cardAtNote, .added, "the Added card first")
        XCTAssertEqual(rig.notes.count, 1)
        XCTAssertTrue(rig.notes.first?.hasPrefix("Added to calendar: Northbridge Hackathon, ") == true, "\(rig.notes)")
        let sentAtNote = try XCTUnwrap(rig.sentAtNote)
        let addedNote = try XCTUnwrap(rig.h.sent.indices.first { i in
            if case .userText(let text) = rig.h.sent[i] { return text.contains("the wearer added") }
            return false
        })
        XCTAssertGreaterThanOrEqual(addedNote, sentAtNote, "the model's note after the vault note")
        guard case .userText(let note) = rig.h.sent[addedNote] else { return XCTFail("no note") }
        XCTAssertTrue(note.hasPrefix(CaptureMessage.notePrefix), note)
        XCTAssertTrue(note.contains(CaptureMessage.dataLabel), note)
        XCTAssertFalse(note.contains("Northbridge") || note.contains("Hackathon") || note.contains("Shoreditch"), "title-free: \(note)")
        let claim = rig.h.injected.first { $0.contains("the phone is adding what the wearer is looking at") }
        XCTAssertEqual(claim, CaptureMessage.claimNote(want: .calendar), "M17: told at the claim")
        let card = try XCTUnwrap(rig.history.current?.cards.last)
        XCTAssertEqual(card.kind, "capture")
        XCTAssertTrue(card.summary.hasPrefix("Added to calendar · "), card.summary)
        XCTAssertTrue(rig.h.creates.isEmpty, "nothing spoken, no response for the notes: \(rig.lines)")
        XCTAssertEqual(rig.capture.lastAdded?.refs.map(\.identifier), ["ek-1"], "its Undo")
        XCTAssertNil(rig.capture.run, "the run is over")
        XCTAssertEqual(rig.lastDone(), "added")
        // One photo, read once, in memory: a JPEG.
        XCTAssertEqual(rig.camera.takes.count, 1)
        XCTAssertEqual(rig.reader.reads.count, 1)
        XCTAssertEqual(rig.reader.reads.first?.mime, "image/jpeg")
        XCTAssertGreaterThan(rig.reader.reads.first?.bytes ?? 0, 0)
    }

    /// Anything marked "?" asks: the Add card (Add · Cancel) waits for his pinch; a pinch inside the arm delay does nothing;
    /// a pinch after it writes, and the Added card follows. Nothing is spoken.
    func testHedgedEventAsksThenPinchWrites() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        let id = try XCTUnwrap(rig.cardId)
        XCTAssertTrue(id.hasPrefix(CaptureCard.idPrefix), id)
        XCTAssertEqual(rig.h.lens.mirror?.frame.rail?.primary, .add, "Add is the focused primary")
        XCTAssertEqual(rig.h.lens.debugCardOriginForTests, .provider, "a phone card (presentAppCard, origin provider)")
        XCTAssertEqual(rig.card?.notice, "Time not clear · check")
        XCTAssertTrue(rig.writer.writes.isEmpty, "nothing goes in before his pinch")
        XCTAssertEqual(rig.capture.run?.stage, .deciding)
        // As the card appears: inside the 0.8 s arm delay (C6's one guard): nothing.
        rig.h.lens.debugTapForTests(LensActionTap(action: .add, frameId: id, nonce: "n", monoNs: ProbeClock.monoNs(), sinceSendMs: nil))
        await rig.h.settle(0.3)
        XCTAssertTrue(rig.writer.writes.isEmpty, "an early pinch never adds")
        await rig.h.settle(0.7)
        rig.h.lens.debugTapForTests(LensActionTap(action: .add, frameId: id, nonce: "n", monoNs: ProbeClock.monoNs(), sinceSendMs: nil))
        await rig.h.wait { rig.card?.stage == .added }
        XCTAssertEqual(rig.writer.writes.count, 1)
        XCTAssertEqual(rig.writer.stored.count, 1)
        XCTAssertTrue(rig.h.creates.isEmpty, "a pinch's confirmation is the lens's: \(rig.lines)")
        XCTAssertEqual(rig.lastDone(), "added")
    }

    /// He said "yes" (C10's command gate said run): the confirmation answers his words with one "Added.", the phone's
    /// capture line, said only while the item is still added.
    func testVoiceConfirmedAddSaysAdded() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        // A command the gate did not run never adds.
        rig.h.conversation.captureDecision(.add, frameId: nil, source: .voice, gate: .drop("declined"))
        await rig.h.settle(0.2)
        XCTAssertTrue(rig.writer.writes.isEmpty, "a declined yes never adds")
        rig.h.conversation.captureDecision(.add, frameId: nil, source: .voice, gate: .run)
        await rig.h.wait { rig.card?.stage == .added && rig.said(line: "Added.") }
        XCTAssertEqual(rig.writer.writes.count, 1)
        XCTAssertEqual(rig.lines.filter { $0.contains("Added.") }.count, 1, "once: \(rig.lines)")
        XCTAssertTrue(rig.h.records("tool_create_sent").contains { $0.data["origin"]?.stringValue == CaptureSpeech.reason },
                      "the phone's own capture line")
        XCTAssertFalse(rig.lines.contains { $0.contains("Northbridge") || $0.contains("Shoreditch") }, "never a title or a place")

        // Within 60 s of a side-talk verdict (the bridge's lastSideTalkAt) the same confirmation is lens-only.
        rig.answerLines()
        let saidBefore = rig.lines.count
        rig.nextTurn()
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm && rig.writer.writes.count == 1 }
        rig.h.conversation.lastSideTalkAt = rig.h.conversation.now - 5
        rig.h.conversation.captureDecision(.add, frameId: nil, source: .voice, gate: .run)
        await rig.h.wait { rig.card?.stage == .added && rig.writer.writes.count == 2 }
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.writer.writes.count, 2)
        XCTAssertEqual(rig.lines.count, saidBefore, "no line near side talk: \(rig.lines)")
    }

    /// Nothing dated on the photo: the problem card says so (LensContent.problem, Retry · Done), with its line only when the
    /// lens is away; Retry, within its 30 s, takes a new photo for the same ask (RetryTarget.capture through the router).
    func testNoDateShowsTheProblemCardAndRetryTakesANewPhoto() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = ["document": ["title": "Menu", "kind_guess": "other", "quality": "ok"], "facts": []]
        rig.start(.calendar, day: "friday")
        await rig.h.wait { rig.problem != nil }
        XCTAssertEqual(rig.problem?.fact, "No date found")
        XCTAssertEqual(rig.problem?.wayOut, "Try closer, then ask again")
        XCTAssertEqual(rig.h.lens.mirror?.frame.rail?.primary, .tryAgain, "Retry · Done")
        XCTAssertEqual(rig.h.lens.mirror?.frame.rail?.secondary, .done)
        XCTAssertTrue(rig.h.creates.isEmpty, "lens-only with the lens up")
        XCTAssertTrue(rig.h.injected.contains(CaptureMessage.failedNote(want: .calendar)))
        XCTAssertNil(rig.capture.run)
        XCTAssertEqual(rig.lastDone(), "failed")
        let problemId = try XCTUnwrap(rig.cardId)
        rig.reader.answer = rig.poster()
        await rig.h.settle(2.1)   // LookGuard's 2 s gap after the first still
        rig.h.conversation.handle(lensAction: .tryAgain, frameId: problemId, source: .lens)
        await rig.h.wait { rig.card?.stage == .added }
        XCTAssertEqual(rig.camera.takes.count, 2, "a new photo")
        XCTAssertEqual(rig.writer.writes.count, 1)
        XCTAssertTrue(rig.h.records("capture_start").contains { $0.data["origin"]?.stringValue == "retry" })
    }

    // MARK: Permissions (design §2.8)

    /// Access never asked, and Aster cannot ask now (in the background, or the phone locked): nothing is written; the problem
    /// card says to allow it on the phone, the item waits in the inbox (a permission item), and the one generic notice goes.
    func testPermissionNotInFrontGoesToTheInbox() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.writer.accessNow[.calendar] = .undetermined
        rig.writer.grantOnRequest = nil
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { !rig.inbox.items.isEmpty && rig.problem != nil }
        XCTAssertEqual(rig.problem?.fact, "Allow on your phone")
        XCTAssertEqual(rig.problem?.wayOut, "Tap the notice to finish")
        XCTAssertEqual(rig.writer.requests, [.calendar], "asked once, where the writer asks only with Aster in front")
        XCTAssertTrue(rig.writer.writes.isEmpty, "nothing written")
        XCTAssertTrue(rig.writer.stored.isEmpty)
        let item = try XCTUnwrap(rig.inbox.items.first)
        XCTAssertEqual(item.reason, .permission)
        XCTAssertEqual(item.want, .calendar)
        XCTAssertEqual(item.events.map(\.title), ["Northbridge Hackathon"])
        XCTAssertEqual(rig.notices, [.calendar], "the one generic notice")
        XCTAssertTrue(rig.notes.isEmpty, "no vault note for what did not go in")
        XCTAssertTrue(rig.h.creates.isEmpty, "the lens is up: the card says it")
        XCTAssertEqual(rig.lastDone(), "pending")
    }

    // MARK: Expiry, Undo

    /// The Add card ran out: the item waits on the phone, the model gets a title-free note, and nothing is spoken.
    func testExpiryMovesToTheInbox() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        let id = try XCTUnwrap(rig.cardId)
        let runId = try XCTUnwrap(rig.capture.run?.id)
        let sentBefore = rig.h.sent.count
        rig.h.lens.clearCard(id: id, reason: "ttl")
        await rig.h.wait { !rig.inbox.items.isEmpty }
        let item = try XCTUnwrap(rig.inbox.items.first)
        XCTAssertEqual(item.id, runId)
        XCTAssertEqual(item.reason, .expired)
        XCTAssertEqual(item.events.map(\.title), ["Northbridge Hackathon"])
        let notes = rig.h.sent.dropFirst(sentBefore).compactMap { event -> String? in
            if case .userText(let text) = event { return text }
            return nil
        }
        XCTAssertEqual(notes, [CaptureMessage.parkedNote(want: .calendar)], "one title-free note")
        XCTAssertTrue(rig.h.creates.isEmpty, "no line")
        XCTAssertTrue(rig.writer.writes.isEmpty)
        XCTAssertNil(rig.capture.run)
        XCTAssertEqual(rig.lastDone(), "pending")
    }

    /// The Added card's Undo removes the event and the vault note (the Removed card, nothing spoken). By voice, only an
    /// addressed "undo" within 60 s deletes (it says "Removed."); an unaddressed one never does, nor one after 60 s.
    func testUndoRemovesEventAndNote() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.card?.stage == .added && rig.notes.count == 1 }
        let added = try XCTUnwrap(rig.cardId)
        c.handle(lensAction: .undo, frameId: added, source: .lens)
        await rig.h.wait { rig.card?.stage == .removed }
        XCTAssertEqual(rig.writer.removes.map(\.identifier), ["ek-1"])
        XCTAssertTrue(rig.writer.stored.isEmpty)
        XCTAssertEqual(rig.undone, rig.noteIds, "and its vault note")
        XCTAssertNil(rig.capture.lastAdded)
        XCTAssertTrue(rig.h.creates.isEmpty, "the lens Undo: Removed on the lens only")
        XCTAssertTrue(rig.h.injected.contains(CaptureMessage.removedNote(want: .calendar)))

        // By voice: C10's command gate decides who may say it.
        rig.nextTurn()
        rig.start()
        await rig.h.wait { rig.card?.stage == .added && rig.notes.count == 2 }
        let unaddressed = CaptureCommandGate.decide(CaptureCommandGateInput(command: .undo, addressed: false, verdict: .answered,
                                                                             sinceTranscript: 2, sinceCardSent: 3))
        XCTAssertEqual(unaddressed, .drop("not_addressed"))
        await c.captureUndo(source: .voice, gate: unaddressed)
        XCTAssertEqual(rig.writer.removes.count, 1, "an unaddressed undo never deletes")
        XCTAssertNotNil(rig.capture.lastAdded)
        let addressed = CaptureCommandGate.decide(CaptureCommandGateInput(command: .undo, containsName: true, addressed: true,
                                                                           verdict: .answered, sinceTranscript: 2, sinceCardSent: 3))
        XCTAssertEqual(addressed, .run)
        await c.captureUndo(source: .voice, gate: addressed)
        XCTAssertEqual(rig.writer.removes.count, 2)
        XCTAssertEqual(rig.undone.count, 2)
        await rig.h.wait { rig.said(line: "Removed.") }
        XCTAssertTrue(rig.said(line: "Removed."), "his words get the answer: \(rig.lines)")

        // Past the 60 s voice window: nothing is removed.
        rig.nextTurn()
        rig.start()
        await rig.h.wait { rig.card?.stage == .added && rig.notes.count == 3 }
        rig.capture.lastAdded?.at -= CaptureTiming.undoVoiceWindow + 1
        await c.captureUndo(source: .voice, gate: .run)
        XCTAssertEqual(rig.writer.removes.count, 2, "past 60 s")
        XCTAssertEqual(rig.writer.stored.count, 1)
    }

    /// An Undo pinched on a memory card stays the memory's (the vault's Undo), even with a capture's Undo still open; the
    /// capture's Added card's Undo is the capture's.
    func testUndoOnAMemoryCardStaysTheMemorys() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        // The memory's own save (the vault path): "save that" saves the card just shown, with its Undo.
        let vault = UndoVault()
        let engine = MemoryConversation(vault: vault)
        engine.host = c.tools
        engine.intentWaitSeconds = 0
        c.tools.memoryPath = .vault
        c.tools.memoryEngine = engine
        var options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1, memoryV2: true)
        options.memoryAuto = true
        c.options = options
        var x = c.experience
        x.flagMemoryVault = true
        x.memoryEnabled = true
        c.experience = x
        c.lastShownCard = MemoryUtterance(text: "Flat white 3.40 at Kiln Coffee", at: c.now - 5)
        c.addressedUtterances = [MemoryUtterance(text: "Aster, save that", at: c.now)]
        let save = RealtimeFunctionCall(callId: "call_save", name: "look", arguments: #"{"question":"save that","purpose":"remember"}"#,
                                        itemId: nil, responseId: nil)
        let saved = await c.toolRouterLook(save, origin: .wearerVoice).output
        XCTAssertEqual(saved["status"]?.stringValue, "saved", "precondition: \(saved)")
        let note = try XCTUnwrap(vault.records.first)

        // Then a capture adds an event (its own Undo).
        rig.reader.answer = rig.poster()
        rig.nextTurn()
        rig.start()
        await rig.h.wait { rig.card?.stage == .added && rig.notes.count == 1 }
        XCTAssertEqual(rig.card?.stage, .added, "\(rig.h.records("capture_done").map { $0.data["why"]?.stringValue ?? "" })")
        let added = try XCTUnwrap(rig.cardId)
        c.handle(lensAction: .undo, frameId: "m_saved01", source: .lens)
        await rig.h.wait { !vault.undone.isEmpty }
        XCTAssertEqual(vault.undone, [note.id], "the memory's Undo")
        XCTAssertTrue(rig.writer.removes.isEmpty, "the event stays")
        XCTAssertNotNil(rig.capture.lastAdded)
        XCTAssertTrue(rig.undone.isEmpty)
        c.handle(lensAction: .undo, frameId: added, source: .lens)
        await rig.h.wait { rig.writer.removes.count == 1 }
        XCTAssertEqual(rig.writer.removes.map(\.identifier), ["ek-1"], "the Added card's Undo is the capture's")
        XCTAssertEqual(vault.undone.count, 1)
    }

    // MARK: Renewals (critique B1)

    /// A renewal swap mid-read bumps the controller's generation: the run lives by its id and the conversation's epoch, so the
    /// card still goes up and a pinch writes. Only the camera stage holds the renewal off.
    func testRenewalDuringReadingStillShowsTheCard() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.camera.hold = true
        rig.reader.hold = true
        rig.reader.answer = rig.poster(timePrinted: false)
        XCTAssertTrue(c.renewalFloorFree, "precondition")
        rig.start()
        await rig.h.wait { rig.camera.takes.count == 1 }
        XCTAssertEqual(rig.capture.run?.stage, .camera)
        XCTAssertFalse(c.renewalFloorFree, "the camera stage holds a renewal off, as a look does")
        rig.camera.hold = false
        await rig.h.wait { rig.reader.reads.count == 1 }
        XCTAssertEqual(rig.capture.run?.stage, .reading)
        XCTAssertTrue(c.renewalFloorFree, "reading may straddle a swap")
        let generation = c.generation
        c.generation += 1   // the swap
        rig.reader.hold = false
        await rig.h.wait { rig.card?.stage == .confirm }
        XCTAssertNotEqual(c.generation, generation)
        let id = try XCTUnwrap(rig.cardId)
        c.handle(lensAction: .add, frameId: id, source: .lens)
        await rig.h.wait { rig.card?.stage == .added }
        XCTAssertEqual(rig.writer.stored.count, 1)
    }

    // MARK: Stale pinches and other banners (critique B4)

    /// A pinch on an Add card that already left the lens (parked when it ran out, or replaced by a newer card) never writes;
    /// the item stays on the phone.
    func testPinchOnAParkedOrReplacedCardNeverWrites() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        let parked = try XCTUnwrap(rig.cardId)
        // A pinch carrying another capture frame (one that already left the lens) while this Add card is up never writes.
        c.handle(lensAction: .add, frameId: CaptureCard.idPrefix + "gone0001", source: .lens)
        await rig.h.settle(0.2)
        XCTAssertTrue(rig.writer.writes.isEmpty, "only the run's own card writes")
        XCTAssertEqual(rig.capture.run?.stage, .deciding, "and the Add card still waits")
        rig.h.lens.clearCard(id: parked, reason: "ttl")
        await rig.h.wait { rig.inbox.items.count == 1 }
        c.handle(lensAction: .add, frameId: parked, source: .lens)
        await rig.h.settle(0.3)
        XCTAssertTrue(rig.writer.writes.isEmpty, "a parked card never writes")
        XCTAssertEqual(rig.inbox.items.count, 1, "it stays on the phone")
        XCTAssertTrue(rig.h.records("capture_pinch").contains { $0.data["stale"]?.boolValue == true })

        rig.nextTurn()
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm && rig.cardId != parked }
        let replaced = try XCTUnwrap(rig.cardId)
        _ = await rig.h.lens.presentAppCard(.answer(hero: "18°", lines: ["Sunny"], provenance: nil), rail: nil)
        await rig.h.wait { rig.inbox.items.count == 2 }
        XCTAssertEqual(rig.inbox.items.first?.reason, .superseded)
        c.handle(lensAction: .add, frameId: replaced, source: .lens)
        c.handle(lensAction: .choiceA, frameId: replaced, source: .lens)
        await rig.h.settle(0.3)
        XCTAssertTrue(rig.writer.writes.isEmpty, "a replaced card never writes")
        XCTAssertEqual(rig.inbox.items.count, 2)
    }

    /// A Cancel on another task's banner (a search's, the working state) never drops the capture's read; the capture's own
    /// card's Cancel does: nothing written, nothing parked.
    func testCancelOnAnotherBannerKeepsTheCapture() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.hold = true
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.reader.reads.count == 1 && rig.card?.stage == .reading }
        c.handle(lensAction: .cancel, frameId: "w_search01", source: .lens)
        c.handle(lensAction: .cancel, frameId: "state:working", source: .lens)
        c.handle(lensAction: .cancel, frameId: LensFrames.lookingCardId, source: .lens)
        await rig.h.settle(0.2)
        XCTAssertEqual(rig.capture.run?.stage, .reading, "the read goes on")
        rig.reader.hold = false
        await rig.h.wait { rig.card?.stage == .confirm }
        let id = try XCTUnwrap(rig.cardId)
        c.handle(lensAction: .cancel, frameId: id, source: .lens)
        await rig.h.wait { rig.capture.run == nil }
        XCTAssertNil(rig.card, "its card leaves the lens")
        XCTAssertTrue(rig.writer.writes.isEmpty)
        XCTAssertTrue(rig.inbox.items.isEmpty, "Cancel discards")
        XCTAssertTrue(rig.h.injected.contains(CaptureMessage.cancelledNote(want: .calendar)))
        XCTAssertEqual(rig.lastDone(), "cancelled")
        XCTAssertTrue(rig.h.creates.isEmpty, "nothing spoken")
    }

    // MARK: The locked phone (critique M11)

    /// With the phone locked the approved write waits ("Adds when you unlock"), and the unlock finishes it: written, the
    /// Added card, the vault note. The c8 fix-up: it waits in the inbox as a locked item (approved: never one to decide on
    /// the phone, never offered again), and leaves it once written.
    func testLockedWriteIsDeferredAndCompletesOnUnlock() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.writer.locked = true
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.card?.stage == .deferred }
        XCTAssertEqual(rig.card?.label, "Adds when you unlock")
        XCTAssertTrue(rig.writer.stored.isEmpty)
        XCTAssertEqual(rig.writer.writes.count, 1, "tried once")
        XCTAssertNotNil(rig.capture.deferred)
        XCTAssertTrue(rig.notes.isEmpty)
        XCTAssertEqual(rig.inbox.items.map(\.reason), [.locked], "approved: it waits for the unlock, never as one to decide")
        XCTAssertNil(rig.inbox.reofferCandidate(), "never offered again")
        rig.writer.locked = false
        rig.h.conversation.captureUnlocked()
        await rig.h.wait { rig.card?.stage == .added && rig.notes.count == 1 }
        XCTAssertEqual(rig.writer.stored.count, 1)
        XCTAssertEqual(rig.writer.writes.count, 2)
        XCTAssertNil(rig.capture.deferred)
        XCTAssertTrue(rig.inbox.items.isEmpty, "written: it leaves the inbox")
        XCTAssertNotNil(rig.capture.lastAdded)
        // A second unlock does nothing.
        rig.h.conversation.captureUnlocked()
        await rig.h.settle(0.2)
        XCTAssertEqual(rig.writer.writes.count, 2)
    }

    /// The deferral carries the identifier the locked save returned: at the unlock the run looks it up first, so an item that
    /// went in while locked is never written twice (and its Undo removes that one). Unlocked, a save EventKit took but could
    /// not find again "may be there already": Check your calendar, never a Retry that could add it twice.
    func testWriteVerifiedByIdentifier() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.writer.locked = true
        rig.writer.saveWhileLocked = true
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.card?.stage == .deferred }
        XCTAssertEqual(rig.writer.stored, ["ek-1"], "precondition: it went in while locked")
        rig.writer.locked = false
        rig.h.conversation.captureUnlocked()
        await rig.h.wait { rig.card?.stage == .added }
        XCTAssertEqual(rig.writer.finds, ["ek-1"], "looked up by its identifier first")
        XCTAssertEqual(rig.writer.writes.count, 1, "never written twice")
        XCTAssertEqual(rig.capture.lastAdded?.refs.map(\.identifier), ["ek-1"])
        let added = try XCTUnwrap(rig.cardId)
        rig.h.conversation.handle(lensAction: .undo, frameId: added, source: .lens)
        await rig.h.wait { rig.writer.removes.count == 1 }
        XCTAssertEqual(rig.writer.removes.first?.identifier, "ek-1")

        rig.nextTurn()
        rig.writer.notFound = true
        rig.start()
        await rig.h.wait { rig.problem != nil }
        XCTAssertEqual(rig.problem?.fact, "Check your calendar")
        XCTAssertEqual(rig.problem?.wayOut, "It may be there already")
        XCTAssertEqual(rig.h.lens.mirror?.frame.rail?.primary, .done, "no Retry")
        XCTAssertNil(rig.h.lens.mirror?.frame.rail?.secondary)
        XCTAssertEqual(rig.writer.writes.count, 2, "one try")
        XCTAssertTrue(rig.inbox.items.isEmpty, "it may be in his calendar: not offered again")
    }

    // MARK: The camera (M16, M7)

    /// A second capture's camera stage is a look's Looking: the lens's own clear on Looking takes the first capture's Add
    /// card, and that item waits on the phone (superseded). No prepare-for-camera layer.
    func testPendingAddCardParkedWhenLookingStarts() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        let first = try XCTUnwrap(rig.cardId)
        let firstRun = try XCTUnwrap(rig.capture.run?.id)
        rig.nextTurn()
        rig.camera.hold = true
        rig.start()
        await rig.h.wait { rig.inbox.items.count == 1 }
        XCTAssertEqual(rig.inbox.items.first?.id, firstRun)
        XCTAssertEqual(rig.inbox.items.first?.reason, .superseded)
        XCTAssertTrue(rig.h.records("conv_card_cleared").contains {
            $0.data["frame_id"]?.stringValue == first && $0.data["reason"]?.stringValue == "looking"
        }, "the lens's own clear on Looking")
        XCTAssertEqual(rig.h.conversation.voiceState, .looking(topic: ""), "the capture's camera stage is Looking")
        rig.camera.hold = false
        await rig.h.wait { rig.card?.stage == .confirm && rig.cardId != first }
        XCTAssertTrue(rig.writer.writes.isEmpty)
    }

    /// No camera permission: the existing Meta AI flow runs for the capture. A grant ends the flow with no renewal and the
    /// phone says "Camera's allowed. Ask me again.": the capture never restarts by itself (the scene has changed).
    func testCameraGrantDuringCaptureSaysAskAgainWithoutRenewal() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        final class Asked { var count = 0 }
        let asked = Asked()
        c.addOns.cameraPermission = { .denied }
        c.addOns.cameraWanted = { true }
        c.addOns.requestCameraPermission = {
            asked.count += 1
            return .granted
        }
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.capture.awaitingCamera }
        XCTAssertTrue(rig.capture.awaitingCamera, "the silent check said no: the Meta AI flow, for the capture")
        XCTAssertNil(rig.capture.run, "no photo without the camera permission")
        await rig.h.wait(seconds: 12) {
            rig.answerLines()   // the ask line ("Allow the camera on your phone, in Meta AI.") is said
            return rig.h.records("camera_perm_flow").contains { $0.data["phase"]?.stringValue == "capture_ask_again" }
        }
        // The flow parked the mic for Meta AI and resumes his Talk; the hosted app is not in front, so the test stands in
        // for that Talk (the line waits for the mic, as every phone line does).
        rig.h.conversation.gate.open(.userTalk)
        await rig.h.wait {
            rig.answerLines()
            return rig.said(line: CaptureSpeech.words(.cameraAllowed))
        }
        XCTAssertEqual(asked.count, 1, "Meta AI asked once")
        XCTAssertTrue(rig.said(line: CaptureSpeech.words(.cameraAllowed)),
                      "\(rig.lines) \(rig.h.records("camera_perm_flow").map { $0.data["phase"]?.stringValue ?? "" })")
        XCTAssertFalse(rig.capture.awaitingCamera)
        XCTAssertEqual(c.addOns.camera.phase, .idle, "the flow finished")
        XCTAssertFalse(rig.h.records("camera_perm_flow").contains { $0.data["phase"]?.stringValue == "renew" }, "no renewal")
        XCTAssertNil(rig.capture.run, "never restarted by itself")
        XCTAssertTrue(rig.camera.takes.isEmpty)
        XCTAssertTrue(rig.h.records("tool_create_sent").contains { $0.data["origin"]?.stringValue == CaptureSpeech.reason })
    }

    // MARK: The lens coming back (critique M12; CAP-3)

    /// The result was ready while the lens was away: it waits up to the hold for the lens's return, then goes up (decided
    /// then: a clear event goes in with the lens up). Past the hold it waits on the phone, and the phone says so.
    func testResultWaitsForLensReturn() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.capture.lensReturnHold = 6
        rig.reader.hold = true
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.reader.reads.count == 1 }
        rig.h.lens.debugForceLostForTests()
        rig.reader.hold = false
        await rig.h.wait { rig.capture.run?.heldForLens == true }
        await rig.h.settle(0.3)
        XCTAssertTrue(rig.inbox.items.isEmpty, "held for the lens, not parked")
        XCTAssertTrue(rig.writer.writes.isEmpty, "nothing goes in while he cannot see it")
        rig.h.lens.debugForceAvailableForTests()
        await rig.h.wait { rig.card?.stage == .added }
        XCTAssertEqual(rig.writer.stored.count, 1)
        XCTAssertTrue(rig.inbox.items.isEmpty)

        rig.nextTurn()
        rig.capture.lensReturnHold = 0.3
        rig.reader.hold = true
        rig.start()
        await rig.h.wait { rig.reader.reads.count == 2 }
        rig.h.lens.debugForceLostForTests()
        rig.reader.hold = false
        await rig.h.wait { rig.inbox.items.count == 1 }
        XCTAssertEqual(rig.inbox.items.first?.reason, .lensOff)
        XCTAssertEqual(rig.writer.writes.count, 1, "nothing more went in")
        await rig.h.wait { rig.said(line: CaptureSpeech.words(.onPhone)) }
        XCTAssertTrue(rig.said(line: CaptureSpeech.words(.onPhone)), "\(rig.lines)")
    }

    /// A parked item comes back once on the lens at its next return (a proactive card: it never restarts or covers a busy
    /// lens), as an asking card; a pinch adds it and it leaves the inbox. Another one that runs out again is never offered a
    /// second time.
    func testParkedItemReofferedOnceOnLensReturn() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        let first = try XCTUnwrap(rig.cardId)
        rig.h.lens.clearCard(id: first, reason: "ttl")
        await rig.h.wait { rig.inbox.items.count == 1 }
        let parked = try XCTUnwrap(rig.inbox.items.first?.id)
        rig.h.lens.debugForceLostForTests()
        await rig.h.settle(0.2)
        rig.h.lens.debugForceAvailableForTests()
        await rig.h.wait { rig.card?.stage == .confirm && rig.cardId != first }
        let again = try XCTUnwrap(rig.cardId)
        XCTAssertEqual(rig.inbox.items.first?.reoffered, true, "offered once")
        XCTAssertEqual(rig.h.lens.debugCardOriginForTests, .provider)
        XCTAssertEqual(rig.capture.run?.id, parked)
        c.handle(lensAction: .add, frameId: again, source: .lens)
        await rig.h.wait { rig.card?.stage == .added }
        XCTAssertEqual(rig.writer.stored.count, 1)
        XCTAssertTrue(rig.inbox.items.isEmpty, "added: it leaves the inbox")

        // Another capture's card runs out, comes back once, runs out again: never a second time.
        rig.nextTurn()
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm && rig.cardId != again }
        rig.h.lens.clearCard(id: try XCTUnwrap(rig.cardId), reason: "ttl")
        await rig.h.wait { rig.inbox.items.count == 1 }
        rig.h.lens.debugForceLostForTests()
        await rig.h.settle(0.2)
        rig.h.lens.debugForceAvailableForTests()
        await rig.h.wait { rig.card?.stage == .confirm }
        rig.h.lens.clearCard(id: try XCTUnwrap(rig.cardId), reason: "ttl")
        await rig.h.wait { rig.capture.run == nil && rig.inbox.items.count == 1 }
        rig.h.lens.debugForceLostForTests()
        await rig.h.settle(0.2)
        rig.h.lens.debugForceAvailableForTests()
        await rig.h.settle(0.5)
        XCTAssertNil(rig.card, "never offered a second time")
        XCTAssertEqual(rig.inbox.items.count, 1, "it waits on the phone")
        XCTAssertEqual(rig.writer.writes.count, 1)
    }

    // MARK: Same-turn looks (M16, M7)

    /// The model started a look for "add this…" in the same turn: the capture cancels it (one camera) and waits out the
    /// camera's 2 s gap, then takes its own still.
    func testSameTurnLookIsCancelledAndCaptureRunsAfterTheGap() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        var look = LookRun(callId: "call_look", question: "what is this", topic: "", startedAt: c.now, turnItemId: "item_1")
        look.stage = .capturing
        c.look = look
        rig.reader.answer = rig.poster(timePrinted: false)
        let asked = c.now
        rig.start()
        XCTAssertNil(c.look, "the same turn's look is cancelled: one camera")
        XCTAssertTrue(rig.h.records("look_cancel").contains { $0.data["call_id"]?.stringValue == "call_look" })
        XCTAssertEqual(rig.capture.queued?.stage, .queued, "it waits out the gap")
        XCTAssertNil(rig.capture.run, "no camera yet")
        await rig.h.wait(seconds: 8) { rig.card?.stage == .confirm }
        XCTAssertEqual(rig.camera.takes.count, 1)
        XCTAssertGreaterThanOrEqual((rig.camera.takes.first ?? 0) - asked, LookGuard.minGapAfterStop - 0.1, "after the 2 s gap")
    }

    /// After the claim, a same-turn look is refused busy and creates no response (the capture answers the turn).
    func testSameTurnLookRefusalIsSilent() async throws {
        try await sameTurnLookIsSilent(#"{"question":"what is this"}"#)
    }

    /// The same for look(purpose: remember) ("save this" in a camera-on import-on session).
    func testSameTurnLookRememberRefusalIsSilent() async throws {
        try await sameTurnLookIsSilent(#"{"question":"save this","purpose":"remember"}"#)
    }

    private func sameTurnLookIsSilent(_ arguments: String) async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.camera.takes.count == 1 }
        let creates = rig.h.creates.count
        let call = RealtimeFunctionCall(callId: "call_same_look", name: "look", arguments: arguments, itemId: nil, responseId: nil)
        rig.h.tools.handleCompleted([call], responseHadAudio: false)
        await rig.h.wait { rig.output("call_same_look") != nil }
        let output = try XCTUnwrap(rig.output("call_same_look"))
        XCTAssertTrue(output.contains("\"refused\"") && output.contains("\"busy\""), output)
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.h.creates.count, creates, "no response for it: \(rig.lines)")
        XCTAssertEqual(rig.capture.run?.stage, .camera, "the capture's camera goes on")
        XCTAssertNil(rig.h.conversation.look)
    }

    /// A strict-mode transcript without the name lands while the camera runs: the camera stage is withdrawn, as a look's.
    func testLateStrictTranscriptWithdrawsTheCameraStage() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        c.addressing = AddressingPolicy(strict: true)
        rig.camera.hold = true
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.camera.takes.count == 1 }
        c.lookTurnVerdict(itemId: "item_1", sideTalk: false, transcript: "add this poster to my calendar")
        await rig.h.wait { rig.capture.run == nil && rig.camera.cancelled == 1 }
        XCTAssertEqual(rig.camera.cancelled, 1, "the camera stopped")
        XCTAssertTrue(rig.reader.reads.isEmpty, "nothing read")
        XCTAssertNil(rig.card)
        XCTAssertTrue(rig.h.records("capture_refused").contains {
            $0.data["reason"]?.stringValue == "not_addressed" && $0.data["late"]?.boolValue == true
        })
        XCTAssertNotEqual(c.voiceState, .looking(topic: ""))
    }

    /// Hide on the reading card (an `e_` card) clears it; the read goes on and the result card still goes up.
    func testReadingHideKeepsTheRun() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.hold = true
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.reader.reads.count == 1 && rig.card?.stage == .reading }
        let reading = try XCTUnwrap(rig.cardId)
        XCTAssertTrue(reading.hasPrefix(CaptureCard.idPrefix), "the capture's own card (B4)")
        XCTAssertEqual(rig.h.lens.mirror?.frame.rail?.primary, .hide)
        rig.h.lens.debugTapForTests(LensActionTap(action: .hide, frameId: reading, nonce: "n", monoNs: ProbeClock.monoNs(),
                                                  sinceSendMs: nil))
        await rig.h.wait { rig.card == nil }
        XCTAssertEqual(rig.capture.run?.stage, .reading, "the read goes on")
        rig.reader.hold = false
        await rig.h.wait { rig.card?.stage == .confirm }
        XCTAssertEqual(rig.card?.items.first?.title, "Northbridge Hackathon")
    }

    // MARK: Forget everything (the 26 Oct round)

    /// Forget everything's hooks run (the lens's, then the capture's, as AppModel registers them): the capture card leaves
    /// the lens and its item is dropped, never parked (its clear arrives after the hooks); the run, the open Undo and a
    /// write waiting for the unlock go too. A read still running at the wipe puts nothing up when it ends. (The hook drops
    /// the run before the card's forget_everything clear arrives, so that clear finds nothing here: CaptureCardClear's own
    /// drop rule is defence in depth, held by CaptureRunRulesTests and ForgetEverythingWiringTests' source pin.)
    func testForgetEverythingDropsTheCardAndTheRun() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        func wipe() {
            rig.h.lens.forgetEverything()
            c.captureForgetEverything()
        }
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.card?.stage == .added && rig.notes.count == 1 }
        rig.nextTurn()
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        wipe()
        await rig.h.settle(0.3)
        XCTAssertNil(rig.card, "the card left the lens")
        XCTAssertTrue(rig.h.records("conv_card_cleared").contains { $0.data["reason"]?.stringValue == "forget_everything" })
        XCTAssertNil(rig.capture.run)
        XCTAssertNil(rig.capture.lastAdded, "its Undo goes")
        XCTAssertTrue(rig.inbox.items.isEmpty, "dropped, never parked")
        await c.captureUndo(source: .voice, gate: .run)
        XCTAssertTrue(rig.writer.removes.isEmpty, "nothing left to undo")

        // A read still running at the wipe: nothing goes up when it ends.
        rig.nextTurn()
        rig.reader.hold = true
        rig.start()
        await rig.h.wait { rig.reader.reads.count == 3 }
        wipe()
        rig.reader.hold = false
        await rig.h.settle(0.5)
        XCTAssertNil(rig.card)
        XCTAssertNil(rig.capture.run)
        XCTAssertTrue(rig.inbox.items.isEmpty)

        // A write waiting for the unlock goes too.
        rig.nextTurn()
        rig.writer.locked = true
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.card?.stage == .deferred }
        wipe()
        XCTAssertNil(rig.capture.deferred)
        rig.writer.locked = false
        c.captureUnlocked()
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.writer.stored, ["ek-1"], "only what went in before the wipe (his calendar keeps it)")
        XCTAssertEqual(rig.writer.writes.count, 2, "the deferred one is never written")
    }

    // MARK: Off the record mid-run (the c8 fix-up)

    /// He went off the record after the ask, before his pinch (the read takes seconds and the card waits up to 18 s): the
    /// event still goes in (his explicit act, design §8), but no vault note and no History card, exactly as if he had been
    /// off the record at the ask (going off the record covers the whole conversation). The model's note stays title-free.
    func testOffTheRecordBeforeThePinchKeepsNoNote() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        let id = try XCTUnwrap(rig.cardId)
        XCTAssertFalse(rig.capture.run?.offRecord ?? true, "precondition: on the record at the ask")
        c.setOffRecord(true)
        c.handle(lensAction: .add, frameId: id, source: .lens)
        await rig.h.wait { rig.card?.stage == .added }
        await rig.h.settle(0.2)
        XCTAssertEqual(rig.writer.stored.count, 1, "his pinch still adds it")
        XCTAssertTrue(rig.notes.isEmpty, "no vault note: \(rig.notes)")
        XCTAssertTrue(rig.h.records("capture_memory").contains { $0.data["code"]?.stringValue == "off_record" })
        XCTAssertFalse(rig.history.current?.cards.contains { $0.kind == "capture" } == true, "no History card")
        XCTAssertFalse(rig.h.injected.contains { $0.contains("Northbridge") || $0.contains("Shoreditch") }, "title-free")
        XCTAssertEqual(rig.lastDone(), "added")
    }

    /// Off the record after the ask, and the Add card runs out: the item waits in RAM only (never sealed into the file), as
    /// one parked off the record does.
    func testOffTheRecordBeforeTheCardRunsOutParksInRAMOnly() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        let id = try XCTUnwrap(rig.cardId)
        rig.h.conversation.setOffRecord(true)
        rig.h.lens.clearCard(id: id, reason: "ttl")
        await rig.h.wait { !rig.inbox.items.isEmpty }
        XCTAssertEqual(rig.inbox.items.first?.offRecord, true, "parked as off the record: never in the file")
        XCTAssertEqual(rig.inbox.items.first?.reason, .expired)
    }

    /// Off the record after the ask, and the conversation ends while the photo is read (its end resets off the record for
    /// the next one): the result waits on the phone in RAM only, since that conversation went off the record.
    func testOffTheRecordThenTheConversationEndsWhileReadingParksInRAMOnly() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.hold = true
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.reader.reads.count == 1 }
        c.setOffRecord(true)
        // The end, as far as the capture sees it: off the record reset (resetMemoryConversation) and no live conversation.
        c.resetMemoryConversation()
        c.phase = .off
        XCTAssertFalse(c.offRecord, "precondition: the next conversation starts on the record")
        rig.reader.hold = false
        await rig.h.wait { !rig.inbox.items.isEmpty }
        XCTAssertEqual(rig.inbox.items.first?.reason, .noConversation)
        XCTAssertEqual(rig.inbox.items.first?.offRecord, true, "its conversation went off the record: RAM only")
        XCTAssertTrue(rig.writer.writes.isEmpty)
    }

    /// An item this conversation parked before he went off the record goes off the record with it (RAM only from then on);
    /// one an earlier conversation parked stays as it was. Offered again on the lens and added, it saves no vault note.
    func testGoingOffTheRecordTakesThisConversationsParkedItemsWithIt() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        let earlier = try XCTUnwrap(rig.capture.run?.id)
        rig.h.lens.clearCard(id: try XCTUnwrap(rig.cardId), reason: "ttl")
        await rig.h.wait { rig.inbox.items.count == 1 }
        // A new conversation (beginConversationIfNeeded bumps the epoch): its own capture runs out too.
        rig.capture.conversationEpoch += 1
        rig.nextTurn()
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm && rig.capture.run?.id != earlier }
        let mine = try XCTUnwrap(rig.capture.run?.id)
        let mineCard = try XCTUnwrap(rig.cardId)
        rig.h.lens.clearCard(id: mineCard, reason: "ttl")
        await rig.h.wait { rig.inbox.items.count == 2 }
        XCTAssertEqual(rig.inbox.items.map(\.offRecord), [false, false], "precondition: both on the record")
        c.setOffRecord(true)
        XCTAssertEqual(rig.inbox.items.first { $0.id == mine }?.offRecord, true, "this conversation's item: RAM only now")
        XCTAssertEqual(rig.inbox.items.first { $0.id == earlier }?.offRecord, false, "an earlier conversation's stays")
        // Offered again (the newest) and added: no vault note.
        rig.h.lens.debugForceLostForTests()
        await rig.h.settle(0.2)
        rig.h.lens.debugForceAvailableForTests()
        await rig.h.wait { rig.card?.stage == .confirm && rig.cardId != mineCard }
        XCTAssertEqual(rig.capture.run?.id, mine, "precondition: offered again")
        c.handle(lensAction: .add, frameId: try XCTUnwrap(rig.cardId), source: .lens)
        await rig.h.wait { rig.card?.stage == .added }
        await rig.h.settle(0.2)
        XCTAssertEqual(rig.writer.stored.count, 1)
        XCTAssertTrue(rig.notes.isEmpty, "no vault note: \(rig.notes)")
    }

    // MARK: CAP-1 needs a lens that takes the card (the c8 fix-up)

    /// CAP-1 adds at once only when the Added card can go up now: with the lens available but its conversation reconnecting
    /// (LensController.readyForCard refuses cards then), a clear event is held for the lens (M12's hold), never written
    /// unseen; it goes in, with its Added card, once the lens takes cards again. Reconnecting past the hold, it waits on
    /// the phone and nothing is written.
    func testNoAutoAddWhileTheLensTakesNoCard() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.capture.lensReturnHold = 6
        rig.reader.hold = true
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.reader.reads.count == 1 }
        var v = VoiceLensSnapshot()
        v.voice = .reconnecting(attempt: 1, of: 3)
        rig.h.lens.voiceChanged(v)
        XCTAssertEqual(rig.h.lens.availability, .available, "precondition: the lens is up")
        XCTAssertFalse(rig.h.lens.takesCardNow, "precondition: it takes no card while its conversation reconnects")
        rig.reader.hold = false
        await rig.h.wait(seconds: 3) { rig.capture.run?.heldForLens == true || !rig.writer.writes.isEmpty }
        await rig.h.settle(0.5)
        XCTAssertTrue(rig.writer.writes.isEmpty, "never written unseen (card \(String(describing: rig.card?.stage)))")
        XCTAssertEqual(rig.capture.run?.heldForLens, true, "held for the lens")
        XCTAssertTrue(rig.inbox.items.isEmpty)
        v.voice = .listening
        rig.h.lens.voiceChanged(v)
        await rig.h.wait { rig.card?.stage == .added }
        XCTAssertEqual(rig.writer.stored.count, 1, "in, with its Added card")
        XCTAssertEqual(rig.card?.stage, .added)
        // Reconnecting past the hold: it waits on the phone, nothing more is written.
        rig.nextTurn()
        rig.capture.lensReturnHold = 0.4
        rig.reader.hold = true
        rig.start()
        await rig.h.wait { rig.reader.reads.count == 2 }
        v.voice = .reconnecting(attempt: 1, of: 3)
        rig.h.lens.voiceChanged(v)
        rig.reader.hold = false
        await rig.h.wait { rig.inbox.items.count == 1 || rig.writer.writes.count > 1 }
        XCTAssertEqual(rig.inbox.items.first?.reason, .lensOff)
        XCTAssertEqual(rig.writer.writes.count, 1, "nothing more went in")
    }

    // MARK: Cancel by frame id (critique B4; the c8 fix-up)

    /// A late Cancel on a capture card that already left the lens (parked when it ran out, the display lagging) never drops
    /// the next capture's read: it is stale, and does nothing.
    func testCancelOnAParkedCaptureCardKeepsTheNextRead() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        let parked = try XCTUnwrap(rig.cardId)
        rig.h.lens.clearCard(id: parked, reason: "ttl")
        await rig.h.wait { rig.inbox.items.count == 1 }
        rig.nextTurn()
        rig.reader.hold = true
        rig.start()
        await rig.h.wait { rig.reader.reads.count == 2 && rig.card?.stage == .reading }
        XCTAssertEqual(rig.capture.run?.stage, .reading, "precondition: the second capture reads")
        let staleBefore = rig.h.records("capture_pinch").filter { $0.data["stale"]?.boolValue == true }.count
        c.handle(lensAction: .cancel, frameId: parked, source: .lens)
        await rig.h.settle(0.2)
        XCTAssertEqual(rig.capture.run?.stage, .reading, "a Cancel on another (parked) capture card never drops this read")
        XCTAssertEqual(rig.card?.stage, .reading, "its reading card stays")
        XCTAssertEqual(rig.inbox.items.count, 1, "the parked one still waits")
        XCTAssertEqual(rig.h.records("capture_pinch").filter { $0.data["stale"]?.boolValue == true }.count, staleBefore + 1)
        rig.reader.hold = false
        await rig.h.wait { rig.card?.stage == .confirm }
        XCTAssertEqual(rig.card?.stage, .confirm, "the read went on")
    }

    /// Cancel on the first capture's Add card while a second capture waits out its camera gap cancels the first (its card
    /// goes, nothing is parked) and never the waiting one, which then runs.
    func testCancelOnTheAddCardNeverCancelsTheQueuedCapture() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        let first = try XCTUnwrap(rig.cardId)
        let firstRun = try XCTUnwrap(rig.capture.run?.id)
        rig.nextTurn()
        rig.capture.cameraStoppedAt = c.now
        rig.start()
        let queued = try XCTUnwrap(rig.capture.queued?.id, "precondition: the second waits out the gap")
        c.handle(lensAction: .cancel, frameId: first, source: .lens)
        await rig.h.settle(0.2)
        XCTAssertNotEqual(rig.capture.run?.id, firstRun, "the first capture is cancelled")
        XCTAssertNotEqual(rig.cardId, first, "its card left the lens")
        XCTAssertEqual(rig.capture.queued?.id ?? rig.capture.run?.id, queued, "the waiting capture goes on")
        XCTAssertTrue(rig.inbox.items.isEmpty, "Cancel discards: nothing parked")
        await rig.h.wait { rig.card?.stage == .confirm && rig.capture.run?.id == queued }
        XCTAssertEqual(rig.capture.run?.id, queued, "it ran")
        XCTAssertEqual(rig.camera.takes.count, 2)
        XCTAssertTrue(rig.writer.writes.isEmpty)
    }

    // MARK: After each await of the add (the c8 fix-up)

    /// Forget everything lands while an "all" add saves its vault notes: nothing more is saved, the note whose save was on
    /// its way is undone (no Undo could reach it), and no History card follows; the Undo state stays gone.
    func testWipeDuringTheNotesSavesNoMoreNotes() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.answer = rig.twoEvents()
        rig.start()
        await rig.h.wait { rig.card?.stage == .choose }
        final class Box { var saved: [UUID] = [] }
        let box = Box()
        rig.capture.saveNote = { [unowned rig, unowned c] text, _ in
            let record = CaptureRig.record(text, source: .lensSave)
            box.saved.append(record.id)
            if box.saved.count == 1 {
                rig.h.lens.forgetEverything()
                c.captureForgetEverything()
            }
            return .saved(record, replaced: nil)
        }
        c.captureDecision(.all, frameId: nil, source: .voice, gate: .run)
        await rig.h.wait { !box.saved.isEmpty && rig.capture.run == nil }
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.writer.writes.count, 2, "precondition: both went in before the wipe")
        XCTAssertEqual(box.saved.count, 1, "no note saved after the wipe")
        XCTAssertEqual(rig.undone, box.saved, "the note on its way at the wipe is undone")
        XCTAssertNil(rig.capture.lastAdded, "the wipe's Undo state stays gone")
        XCTAssertFalse(rig.history.current?.cards.contains { $0.kind == "capture" } == true, "no History card after the wipe")
    }

    /// A spoken "undo" (C10's gate said run) lands while the add saves its vault notes: both events go, the note whose save
    /// was on its way is undone as soon as it returns (its id was never recorded for the Undo), no later note is saved, and
    /// no History card or "Added." follows.
    func testUndoDuringTheNotesLeavesNoNoteBehind() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.answer = rig.twoEvents()
        rig.start()
        await rig.h.wait { rig.card?.stage == .choose }
        final class Box { var saved: [UUID] = [] }
        let box = Box()
        rig.capture.saveNote = { [unowned c] text, _ in
            let record = CaptureRig.record(text, source: .lensSave)
            box.saved.append(record.id)
            if box.saved.count == 1 { await c.captureUndo(source: .voice, gate: .run) }
            return .saved(record, replaced: nil)
        }
        c.captureDecision(.all, frameId: nil, source: .voice, gate: .run)
        await rig.h.wait { rig.writer.removes.count == 2 && rig.capture.run == nil }
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.writer.removes.count, 2, "both events removed")
        XCTAssertTrue(rig.writer.stored.isEmpty)
        XCTAssertEqual(box.saved.count, 1, "no note saved after the Undo")
        XCTAssertEqual(rig.undone, box.saved, "the note on its way is undone")
        XCTAssertFalse(rig.history.current?.cards.contains { $0.kind == "capture" } == true, "no History card")
        XCTAssertFalse(rig.said(line: "Added."), "\(rig.lines)")
    }

    /// Forget everything lands during an "all" add's writes: nothing more is written (what went in stays in his calendar:
    /// the wipe leaves Calendar alone), and no Added card, vault note or History card follows.
    func testWipeDuringTheWritesWritesNoMore() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.answer = rig.twoEvents()
        rig.start()
        await rig.h.wait { rig.card?.stage == .choose }
        rig.writer.onWrite = { [unowned rig, unowned c] count in
            guard count == 1 else { return }
            rig.h.lens.forgetEverything()
            c.captureForgetEverything()
        }
        c.captureDecision(.all, frameId: nil, source: .voice, gate: .run)
        await rig.h.wait { !rig.writer.writes.isEmpty && rig.capture.run == nil }
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.writer.writes.count, 1, "nothing more written after the wipe")
        XCTAssertNotEqual(rig.card?.stage, .added, "no Added card")
        XCTAssertTrue(rig.notes.isEmpty, "no vault note: \(rig.notes)")
        XCTAssertNil(rig.capture.lastAdded)
        XCTAssertFalse(rig.history.current?.cards.contains { $0.kind == "capture" } == true, "no History card")
    }

    // MARK: A failed save waits as write_failed (the c8 fix-up)

    /// The save failed with nothing written: "Couldn't add it · Try again on your phone", and the item waits on the phone as
    /// a failed write (never as a permission item, which C9's Home list would show as "Allow …"); it is not offered again
    /// on the lens.
    func testAFailedSaveWaitsAsAFailedWrite() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.writer.failCode = "save_failed"
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.problem != nil && !rig.inbox.items.isEmpty }
        XCTAssertEqual(rig.problem?.fact, "Couldn't add it")
        XCTAssertEqual(rig.problem?.wayOut, "Try again on your phone")
        XCTAssertEqual(rig.inbox.items.first?.reason, .writeFailed)
        XCTAssertTrue(rig.writer.stored.isEmpty)
        XCTAssertTrue(rig.notices.isEmpty, "no access notice for a failed save")
    }

    // MARK: A write approved while locked is kept until it is written (critique M11; the c8 fix-up)

    /// The approved write waits in the inbox's sealed file as a locked item, so a relaunch keeps it; the next unlock (or
    /// Aster coming to the front: AppModel+Capture's activation observer calls the same hook) writes it, looked up first by
    /// the identifier its locked save returned, and it leaves the inbox. With no conversation of its own after the relaunch,
    /// no card goes up, nothing is said and the model is told nothing; the vault note is saved.
    func testADeferredWriteSurvivesARelaunch() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        let dir = rig.h.dir.appendingPathComponent("capture-inbox", isDirectory: true)
        let key = Data(repeating: 9, count: 32)
        rig.capture.inbox = CaptureInbox(directory: dir, masterKey: { key }, log: rig.h.log)
        rig.writer.locked = true
        rig.writer.saveWhileLocked = true
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.card?.stage == .deferred }
        let waiting = try XCTUnwrap(rig.capture.inbox?.items.first, "it waits in the inbox")
        XCTAssertEqual(waiting.reason.rawValue, "locked")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(CaptureInboxSeal.fileName).path),
                      "sealed into the file")
        // The relaunch: a new inbox over the same file, nothing of the run in RAM, a new conversation.
        let relaunched = CaptureInbox(directory: dir, masterKey: { key }, log: rig.h.log)
        relaunched.refresh()
        XCTAssertEqual(relaunched.items.map(\.id), [waiting.id])
        rig.relaunch(inbox: relaunched)
        rig.writer.locked = false
        let sentBefore = rig.h.sent.count
        c.captureUnlocked()
        await rig.h.wait { relaunched.items.isEmpty && rig.notes.count == 1 }
        await rig.h.settle(0.2)
        XCTAssertEqual(rig.writer.finds, ["ek-1"], "looked up by its identifier first")
        XCTAssertEqual(rig.writer.writes.count, 1, "never written twice")
        XCTAssertEqual(rig.writer.stored, ["ek-1"])
        XCTAssertEqual(rig.notes.count, 1, "the vault note")
        XCTAssertTrue(relaunched.items.isEmpty, "it leaves the inbox")
        XCTAssertNotEqual(rig.card?.stage, .added, "not its conversation: no card")
        XCTAssertTrue(rig.h.creates.isEmpty, "nothing said: \(rig.lines)")
        XCTAssertFalse(rig.h.sent.dropFirst(sentBefore).contains { event in
            if case .userText(let text) = event { return text.contains("the wearer added") }
            return false
        }, "the model is not told in another conversation")
    }

    /// Two captures approved while locked in one conversation both wait (each its own locked item), and the unlock writes
    /// both; one he dismissed on the phone meanwhile (C9's Home list) is never written.
    func testEveryWriteApprovedWhileLockedIsKept() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.writer.locked = true
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.card?.stage == .deferred }
        await rig.h.settle(2.1)   // LookGuard's 2 s gap after the first still
        rig.nextTurn()
        rig.reader.answer = rig.poster(title: "Riverside Book Fair", inDays: 12, place: nil)
        rig.start()
        await rig.h.wait { rig.writer.writes.count == 2 && rig.capture.run == nil }
        rig.nextTurn()
        rig.reader.answer = rig.poster(title: "Harbour Quiz Night", inDays: 14, place: nil)
        await rig.h.settle(2.1)
        rig.start()
        await rig.h.wait { rig.writer.writes.count == 3 && rig.capture.run == nil }
        XCTAssertEqual(rig.inbox.items.count, 3, "each waits: \(rig.inbox.items.map(\.reason.rawValue))")
        let quiz = try XCTUnwrap(rig.inbox.items.first { $0.events.first?.title == "Harbour Quiz Night" }?.id)
        XCTAssertTrue(rig.inbox.dismiss(id: quiz), "dismissed on the phone")
        rig.writer.locked = false
        rig.h.conversation.captureUnlocked()
        await rig.h.wait { rig.writer.stored.count == 2 && rig.inbox.items.isEmpty }
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.writer.writes.map(\.title).suffix(2).sorted(), ["Northbridge Hackathon", "Riverside Book Fair"])
        XCTAssertEqual(rig.writer.stored.count, 2, "both written; the dismissed one never")
        XCTAssertTrue(rig.inbox.items.isEmpty)
    }

    /// A parked item offered again and approved while the phone is locked stays in the inbox (now a write waiting for the
    /// unlock) until the unlock writes it; then it leaves.
    func testAReofferedItemApprovedWhileLockedStaysInTheInbox() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        let first = try XCTUnwrap(rig.cardId)
        rig.h.lens.clearCard(id: first, reason: "ttl")
        await rig.h.wait { rig.inbox.items.count == 1 }
        let parked = try XCTUnwrap(rig.inbox.items.first?.id)
        rig.h.lens.debugForceLostForTests()
        await rig.h.settle(0.2)
        rig.h.lens.debugForceAvailableForTests()
        await rig.h.wait { rig.card?.stage == .confirm && rig.cardId != first }
        rig.writer.locked = true
        c.handle(lensAction: .add, frameId: try XCTUnwrap(rig.cardId), source: .lens)
        await rig.h.wait { rig.card?.stage == .deferred }
        XCTAssertEqual(rig.inbox.items.map(\.id), [parked], "still in the inbox")
        XCTAssertEqual(rig.inbox.items.first?.reason.rawValue, "locked")
        rig.writer.locked = false
        c.captureUnlocked()
        await rig.h.wait { rig.writer.stored.count == 1 }
        await rig.h.wait { rig.inbox.items.isEmpty }
        XCTAssertTrue(rig.inbox.items.isEmpty, "written: it leaves the inbox")
    }

    // MARK: An add that stops partway (the c8 fix-up)

    /// An "all" add whose second save fails after the first went in: the first is Added (its Undo covers it) and the second
    /// waits on the phone as a failed write, never dropped; the Added card says one more is on the phone.
    func testAPartlyFailedAddParksWhatDidNotGoIn() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.answer = rig.twoEvents()
        rig.start()
        await rig.h.wait { rig.card?.stage == .choose }
        rig.writer.onWrite = { [unowned rig] count in if count == 2 { rig.writer.failCode = "save_failed" } }
        c.captureDecision(.all, frameId: nil, source: .voice, gate: .run)
        await rig.h.wait { rig.card?.stage == .added && rig.notes.count == 1 }
        await rig.h.settle(0.2)
        XCTAssertEqual(rig.writer.stored, ["ek-1"], "the first went in")
        XCTAssertEqual(rig.capture.lastAdded?.refs.map(\.identifier), ["ek-1"], "its Undo")
        let rest = try XCTUnwrap(rig.inbox.items.first, "the second waits on the phone")
        XCTAssertEqual(rest.reason.rawValue, "write_failed")
        XCTAssertEqual(rest.events.map(\.title), ["Riverside Book Fair"])
        XCTAssertEqual(rig.card?.items.map(\.title), ["Northbridge Hackathon"])
        XCTAssertEqual(rig.card?.notice, "+1 more on your phone")
        c.handle(lensAction: .undo, frameId: try XCTUnwrap(rig.cardId), source: .lens)
        await rig.h.wait { rig.writer.removes.count == 1 }
        XCTAssertEqual(rig.writer.removes.map(\.identifier), ["ek-1"])
        XCTAssertEqual(rig.inbox.items.count, 1, "what never went in still waits")
    }

    /// An "all" add the phone locks partway through: the first goes in now (the Added card), the rest waits for the
    /// unlock, and then one Undo covers both: the unlock's Added card lists both, and its Undo removes both.
    func testALockPartwayIsOneAddWithOneUndo() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.answer = rig.twoEvents()
        rig.start()
        await rig.h.wait { rig.card?.stage == .choose }
        rig.writer.onWrite = { [unowned rig] count in if count == 2 { rig.writer.locked = true } }
        c.captureDecision(.all, frameId: nil, source: .voice, gate: .run)
        await rig.h.wait { rig.card?.stage == .added && !rig.inbox.items.isEmpty }
        XCTAssertEqual(rig.writer.stored, ["ek-1"])
        XCTAssertEqual(rig.inbox.items.first?.events.map(\.title), ["Riverside Book Fair"], "the rest waits for the unlock")
        rig.writer.onWrite = nil
        rig.writer.locked = false
        c.captureUnlocked()
        await rig.h.wait { rig.writer.stored.count == 2 && rig.card?.items.count == 2 }
        await rig.h.settle(0.2)
        XCTAssertEqual(rig.capture.lastAdded?.refs.map(\.identifier), ["ek-1", "ek-3"], "one Undo for both")
        XCTAssertEqual(rig.card?.stage, .added)
        XCTAssertEqual(rig.card?.items.map(\.title), ["Northbridge Hackathon", "Riverside Book Fair"])
        XCTAssertTrue(rig.inbox.items.isEmpty)
        c.handle(lensAction: .undo, frameId: try XCTUnwrap(rig.cardId), source: .lens)
        await rig.h.wait { rig.writer.removes.count == 2 }
        XCTAssertEqual(Set(rig.writer.removes.map(\.identifier)), ["ek-1", "ek-3"])
        XCTAssertTrue(rig.writer.stored.isEmpty)
        XCTAssertEqual(rig.undone.count, 2, "both vault notes")
    }

    // MARK: Rules no test held (the c8 fix-up)

    /// Critique B4's second check: a pinch on the Add card that reaches the capture after a newer card took the lens, but
    /// before that card's clear does (the lens's events run in order, so a tap queued before the replacement comes
    /// first), never writes: the run's card is no longer the lens's. The item then waits on the phone.
    func testAPinchHandledAfterANewerCardTookTheLensNeverWrites() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        let add = try XCTUnwrap(rig.cardId)
        _ = await rig.h.lens.presentAppCard(.answer(hero: "18°", lines: ["Sunny"], provenance: nil), rail: nil)
        XCTAssertNotEqual(rig.cardId, add, "precondition: the lens shows the newer card")
        XCTAssertEqual(rig.capture.run?.cardId, add, "precondition: the capture has not had the Add card's clear yet")
        c.handle(lensAction: .add, frameId: add, source: .lens)
        await rig.h.settle(0.3)
        XCTAssertTrue(rig.writer.writes.isEmpty, "never written: the Add card is not the lens's any more")
        XCTAssertTrue(rig.h.records("capture_pinch").contains { $0.data["stale"]?.boolValue == true })
        await rig.h.wait { rig.inbox.items.count == 1 }
        XCTAssertEqual(rig.inbox.items.first?.reason, .superseded, "it waits on the phone")
    }

    /// Quiet mode ("Output: lens only", M14): the capture says nothing it would otherwise say: no "Still reading the last
    /// one." for an ask while one reads, no camera refusal's own line ("I've looked a lot just now."), no "Added." after a
    /// spoken yes. Out of quiet mode the first two asks say theirs (the control; testVoiceConfirmedAddSaysAdded is the
    /// third's).
    func testQuietModeSaysNothing() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        let tooMany = try XCTUnwrap(LookProblems.forRefusal(.tooMany).line)
        func refusals(_ reason: String) -> Int {
            rig.h.records("capture_refused").filter { $0.data["reason"]?.stringValue == reason }.count
        }
        // An ask while another capture reads, past LookGuard's 2 s gap: refused at once ("Still reading the last one.").
        func askWhileReading() async throws {
            rig.reader.hold = true
            rig.reader.answer = rig.poster(timePrinted: false)
            rig.nextTurn()
            rig.capture.cameraStoppedAt = c.now - 3
            rig.start()
            await rig.h.wait { rig.capture.run?.stage == .reading }
            let before = refusals("capture_busy")
            rig.nextTurn()
            rig.capture.cameraStoppedAt = c.now - 3
            rig.start()
            await rig.h.wait { refusals("capture_busy") == before + 1 }
            XCTAssertEqual(refusals("capture_busy"), before + 1, "precondition: refused as busy")
            await rig.h.settle(0.3)
            rig.reader.hold = false
            await rig.h.wait { rig.card?.stage == .confirm }
            c.cancelCapture(frameId: try XCTUnwrap(rig.cardId), source: "lens")
        }
        // An ask past the loop breaker: refused at once, with the look's own words.
        func askTooOften() async {
            let before = refusals("too_many")
            c.lookStarts = Array(repeating: c.now - 1, count: LookGuard.maxLooksPerWindow)
            rig.nextTurn()
            rig.capture.cameraStoppedAt = c.now - 3
            rig.start()
            await rig.h.wait { refusals("too_many") == before + 1 }
            XCTAssertEqual(refusals("too_many"), before + 1, "precondition: refused, too many")
            await rig.h.settle(0.3)
            c.lookStarts = []
        }
        // The control.
        try await askWhileReading()
        await rig.h.wait { rig.said(line: CaptureSpeech.words(.stillReading)) }
        XCTAssertTrue(rig.said(line: CaptureSpeech.words(.stillReading)), "control: \(rig.lines)")
        rig.answerLines()
        await askTooOften()
        await rig.h.wait { rig.said(line: tooMany) }
        XCTAssertTrue(rig.said(line: tooMany), "control: \(rig.lines)")
        rig.answerLines()
        // Quiet.
        c.setQuiet(true, source: .phone, persist: false)
        XCTAssertTrue(c.quietTarget, "precondition: quiet in effect (the lens is up)")
        let said = rig.lines.count
        try await askWhileReading()
        await askTooOften()
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.nextTurn()
        rig.capture.cameraStoppedAt = c.now - 3
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        c.captureDecision(.add, frameId: nil, source: .voice, gate: .run)
        await rig.h.wait { rig.card?.stage == .added }
        await rig.h.settle(0.5)
        XCTAssertEqual(rig.writer.writes.count, 1, "precondition: the spoken yes added it")
        XCTAssertEqual(rig.lines.count, said, "nothing said in quiet mode: \(rig.lines.dropFirst(said))")
    }

    // MARK: The camera is busy for the other features too (the c8 fix-up)

    /// The capture's camera stage is the camera running for the machine's pinch cards (handsReadings().cameraBusy: they
    /// wait, design §9 case 31) and for the memory offers (the turn context's busy), as a look's is; its read is not.
    func testTheCaptureCameraStageIsCameraBusyForTheOtherFeatures() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        XCTAssertFalse(c.handsReadings().cameraBusy, "precondition")
        XCTAssertFalse(c.toolRouterMemoryTurnContext().busy, "precondition")
        rig.camera.hold = true
        rig.reader.hold = true
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.camera.takes.count == 1 }
        XCTAssertEqual(rig.capture.run?.stage, .camera)
        XCTAssertNil(c.look, "no look of its own")
        XCTAssertTrue(c.handsReadings().cameraBusy, "the machine's decision cards wait")
        XCTAssertTrue(c.toolRouterMemoryTurnContext().busy, "the memory offers wait")
        rig.camera.hold = false
        await rig.h.wait { rig.capture.run?.stage == .reading }
        XCTAssertFalse(c.handsReadings().cameraBusy, "the read is not the camera")
        XCTAssertFalse(c.toolRouterMemoryTurnContext().busy)
    }

    // MARK: capture_done for a write finished at the unlock (the c8 fix-up)

    /// The journal sees how a deferred write ended, not only its "pending": the unlock's add ends the capture again with
    /// capture_done added (why unlock); one whose save fails at the unlock ends pending as a failed write.
    func testADeferredWriteEndsWithCaptureDoneAtTheUnlock() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        func done(_ id: String) -> [ProbeRecord] { rig.h.records("capture_done").filter { $0.data["id"]?.stringValue == id } }
        rig.writer.locked = true
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.card?.stage == .deferred }
        let first = try XCTUnwrap(rig.inbox.items.first?.id)
        XCTAssertEqual(done(first).last?.data["outcome"]?.stringValue, "pending")
        rig.writer.locked = false
        c.captureUnlocked()
        await rig.h.wait { done(first).count == 2 }
        XCTAssertEqual(done(first).last?.data["outcome"]?.stringValue, "added")
        XCTAssertEqual(done(first).last?.data["why"]?.stringValue, "unlock")
        // A save that fails at the unlock.
        await rig.h.settle(2.1)
        rig.nextTurn()
        rig.writer.locked = true
        rig.reader.answer = rig.poster(title: "Riverside Book Fair", inDays: 12, place: nil)
        rig.start()
        await rig.h.wait { rig.inbox.items.count == 1 && rig.capture.run == nil }
        let second = try XCTUnwrap(rig.inbox.items.first?.id)
        rig.writer.locked = false
        rig.writer.failCode = "save_failed"
        c.captureUnlocked()
        await rig.h.wait { done(second).count == 2 }
        XCTAssertEqual(done(second).last?.data["outcome"]?.stringValue, "pending")
        XCTAssertEqual(done(second).last?.data["why"]?.stringValue, "write_failed")
        XCTAssertEqual(rig.inbox.items.first?.reason, .writeFailed, "it waits on the phone")
    }

    // MARK: The access-off line, once it is said (the c8 fix-up)

    /// Calendar access off: with its card up the line is not said, and that does not use up the conversation's one
    /// access-off line: a later denial in the same conversation whose card cannot go up (the lens went as he pinched) says
    /// it.
    func testTheAccessOffLineIsUsedUpOnlyWhenSaid() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        let line = CaptureSpeech.words(.calendarDenied)
        rig.writer.accessNow[.calendar] = .denied
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        c.handle(lensAction: .add, frameId: try XCTUnwrap(rig.cardId), source: .lens)
        await rig.h.wait { rig.problem?.fact == "Calendar access off" }
        await rig.h.settle(0.3)
        XCTAssertFalse(rig.said(line: line), "the card says it: \(rig.lines)")
        await rig.h.settle(2.1)   // LookGuard's 2 s gap
        rig.nextTurn()
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        c.handle(lensAction: .add, frameId: try XCTUnwrap(rig.cardId), source: .lens)
        rig.h.lens.debugForceLostForTests()   // before the write runs: its problem card cannot go up
        await rig.h.wait {
            rig.answerLines()   // the lens's own loss line goes first
            return rig.said(line: line)
        }
        XCTAssertTrue(rig.said(line: line), "said, once the card could not: \(rig.lines)")
        XCTAssertEqual(rig.lines.filter { $0.contains(line) }.count, 1)
    }

    // MARK: A camera refusal's line (the c8 fix-up)

    /// A refusal the look shows as a card (the glasses too warm): with the card up nothing is said, as a camera failure's
    /// rule. A held camera (here the glasses paused) says nothing either: nothing restarts the capture afterwards, so the
    /// look's own "I'll look when your call ends." would be a promise nobody keeps.
    func testCameraRefusalsSayNoLineWithTheirCardUpAndPromiseNothing() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        var warm = LookDeviceSnapshot()
        warm.thermal = "critical"
        c.lookDeviceState = { warm }
        rig.start()
        await rig.h.wait { rig.problem != nil }
        XCTAssertEqual(rig.problem?.fact, "Glasses too warm")
        await rig.h.settle(0.3)
        XCTAssertTrue(rig.h.creates.isEmpty, "the card says it: \(rig.lines)")
        rig.answerLines()
        let before = rig.lines.count
        var paused = LookDeviceSnapshot()
        paused.systemPaused = true
        c.lookDeviceState = { paused }
        rig.nextTurn()
        rig.start()
        await rig.h.wait { rig.h.records("capture_refused").contains { $0.data["reason"]?.stringValue == "held" } }
        await rig.h.settle(0.3)
        XCTAssertFalse(rig.said(line: "I'll look when your call ends."), "no promise: \(rig.lines)")
        XCTAssertEqual(rig.lines.count, before, "nothing said: \(rig.lines.dropFirst(before))")
        XCTAssertTrue(rig.camera.takes.isEmpty)
    }

    // MARK: A re-offer a new capture interrupts (the c8 fix-up)

    /// A new capture's camera takes the run while the parked item's re-offer card is still on its way to the lens (its send
    /// held here): the card went up, so the item counts as offered, and never comes back a second time.
    func testAReofferANewCaptureInterruptsStillCountsAsOffered() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        rig.h.lens.clearCard(id: try XCTUnwrap(rig.cardId), reason: "ttl")
        await rig.h.wait { rig.inbox.items.count == 1 }
        let parked = try XCTUnwrap(rig.inbox.items.first?.id)
        rig.h.display.debugHoldCardSendsForTests = true
        rig.h.lens.debugForceLostForTests()
        await rig.h.settle(0.2)
        rig.h.lens.debugForceAvailableForTests()
        await rig.h.wait { rig.h.display.debugHeldSendCountForTests == 1 }
        XCTAssertEqual(rig.capture.run?.id, parked, "precondition: its re-offer card is on its way")
        rig.nextTurn()
        rig.capture.cameraStoppedAt = c.now - 3
        rig.start()
        await rig.h.wait { rig.capture.run != nil && rig.capture.run?.id != parked }
        XCTAssertNotEqual(rig.capture.run?.id, parked, "precondition: the new capture took the run")
        rig.h.display.debugAnswerHeldSendsForTests(ok: true)
        await rig.h.settle(0.3)
        rig.h.display.debugHoldCardSendsForTests = false
        rig.h.display.debugAnswerHeldSendsForTests(ok: true)
        await rig.h.settle(0.2)
        XCTAssertEqual(rig.inbox.items.first { $0.id == parked }?.reoffered, true, "its card went up: offered once")
    }

    // MARK: - C10: the voice switch-on, through the real server events

    /// The phrase's transcript lands while the model's reply is on (its words already out): the phone claims the turn at
    /// once, cancels that reply once (conv_interrupt why phone_claim, so it is told from a barge-in) and starts one capture:
    /// Looking, one photo. Outside the follow-up window the name is what addresses it (LookGuard's rule 4 passes on it). The
    /// turn's later trigger points (more words, a tool call) decide nothing again.
    func testPhonePathCancelsTheReplyOnceAndStartsOneCapture() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        let item = rig.speak(addressed: false)
        rig.respond("resp_v1", saying: "I can't add ")
        XCTAssertTrue(rig.h.conversation.responseActive)
        let cancels = rig.h.cancels.count
        rig.hear("Aster, add this poster to my calendar", item: item)
        XCTAssertEqual(rig.h.cancels.count, cancels + 1, "the model's reply is cancelled once")
        let interrupts = rig.h.records("conv_interrupt")
        XCTAssertEqual(interrupts.count, 1)
        XCTAssertEqual(interrupts.first?.data["why"]?.stringValue, "phone_claim", "the phone's claim, not a barge-in")
        let intent = try XCTUnwrap(rig.h.records("capture_intent").last)
        XCTAssertEqual(intent.data["route"]?.stringValue, "phone")
        XCTAssertEqual(intent.data["why"]?.stringValue, "physical")
        XCTAssertEqual(intent.data["trigger"]?.stringValue, "transcript")
        XCTAssertEqual(intent.data["reply_audio_before_claim"]?.boolValue, true, "M6: what still leaks is measured")
        XCTAssertEqual(rig.capture.book.owner(turn: rig.h.conversation.wearerTurnCount), .phone)
        await rig.h.wait { rig.h.conversation.voiceState == .looking(topic: "") }
        XCTAssertEqual(rig.h.conversation.voiceState, .looking(topic: ""), "the capture's camera stage")
        XCTAssertEqual(rig.h.records("capture_start").count, 1)
        XCTAssertEqual(rig.h.records("capture_start").first?.data["origin"]?.stringValue, "voice")
        rig.h.server(.outputTranscriptDelta(responseId: "resp_v1", delta: "events."))
        rig.h.server(.functionCallArgumentsDone(RealtimeFunctionCall(callId: "call_q", name: "quick_search",
                                                                       arguments: "{\"query\":\"hackathon\"}", itemId: nil,
                                                                       responseId: "resp_v1")))
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.h.cancels.count, cancels + 1, "never a second cancel")
        XCTAssertEqual(rig.h.records("capture_intent").count, 1, "decided once per turn")
        XCTAssertEqual(rig.h.records("capture_start").count, 1, "one capture per turn")
        XCTAssertEqual(rig.camera.takes.count, 1, "one photo")
    }

    /// The c10 fix-up (the skeptic's nit): M6's leak measure counts what he hears. The model's reply has finished but its
    /// audio still plays as the phrase's transcript lands: the claim cuts that audio, and reply_audio_before_claim says so.
    func testReplyAudioBeforeClaimCountsAudioStillPlaying() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        let item = rig.speak(addressed: false)
        rig.respond("resp_p", saying: "One moment. ")
        rig.finish("resp_p")
        rig.h.realtime.debugPlayoutActiveForTests = true
        rig.h.conversation.playoutChanged(active: true, monoNs: 0)
        XCTAssertFalse(rig.h.conversation.responseActive, "precondition: the reply finished")
        XCTAssertTrue(rig.h.conversation.asterSpeaking, "precondition: its audio still plays")
        rig.hear("Aster, add this poster to my calendar", item: item)
        let intent = try XCTUnwrap(rig.h.records("capture_intent").last)
        rig.h.realtime.debugPlayoutActiveForTests = false
        rig.h.conversation.playoutChanged(active: false, monoNs: 0)
        XCTAssertEqual(intent.data["route"]?.stringValue, "phone")
        XCTAssertEqual(intent.data["reply_audio_before_claim"]?.boolValue, true, "what he heard is counted")
        XCTAssertEqual(rig.h.records("conv_interrupt").last?.data["why"]?.stringValue, "phone_claim", "and cut")
    }

    /// The c10 fix-up (the skeptic's K1): the camera's address rule (LookGuard's rule 4) is the policy's, never the model's
    /// reply alone. An unnamed phrase outside the follow-up window or a Talk, which the model has started to answer (its
    /// words mark the turn addressed), is not the phone's: no claim, no cancel, no photo; the model's reply stands.
    func testTheModelsReplyAloneNeverTakesAPhoto() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        let item = rig.speak(addressed: false)
        rig.respond("resp_m", saying: "Sure, ")
        XCTAssertTrue(rig.h.conversation.turnAddressed, "precondition: the reply addressed the turn")
        XCTAssertFalse(rig.h.conversation.turnAddressedByPolicy, "precondition: the policy did not")
        let cancels = rig.h.cancels.count
        rig.hear("add this poster to my calendar", item: item)
        await rig.h.settle(0.5)
        XCTAssertEqual(rig.h.cancels.count, cancels, "the model's reply stands")
        XCTAssertNil(rig.capture.book.owner(turn: rig.h.conversation.wearerTurnCount), "no claim")
        XCTAssertTrue(rig.h.records("capture_start").isEmpty)
        XCTAssertTrue(rig.camera.takes.isEmpty)
    }

    /// "Aster, add what's in front of me to my calendar" also reads as VoiceCommandParser's "what am I looking at": the turn
    /// the capture claims skips that command (voice_cmd skipped capture). One capture; no Meta AI flow, no renewal for the
    /// camera, no look.
    func testClaimedCaptureSkipsTheLookCommand() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        let words = "Aster, add what's in front of me to my calendar"
        XCTAssertEqual(VoiceCommandParser.parse(words), .look, "the overlap this pins")
        XCTAssertTrue(CaptureVoice.overlapsLookCommand(words))
        let item = rig.speak()
        rig.respond("resp_v1")
        rig.hear(words, item: item)
        await rig.h.wait { !rig.h.records("capture_start").isEmpty }
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.h.records("capture_start").count, 1)
        XCTAssertTrue(rig.h.records("camera_perm_flow").isEmpty, "no Meta AI flow, no renewal: \(rig.h.records("camera_perm_flow").map(\.data))")
        XCTAssertNil(rig.h.conversation.look, "no look")
        let commands = rig.h.records("voice_cmd")
        XCTAssertTrue(commands.contains { $0.data["command"]?.stringValue == "look" && $0.data["skipped"]?.stringValue == "capture" })
        XCTAssertFalse(commands.contains { $0.data["command"]?.stringValue == "look" && $0.data["skipped"] == nil },
                       "perform(voiceCommand: .look) never ran")
        XCTAssertEqual(rig.camera.takes.count, 1)
    }

    /// The transcript landed before the model's response.created: the claim came first, so the reply that starts later for
    /// that item is cancelled as it is created, once.
    func testLaterResponseForTheClaimedItemIsCancelledOnce() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        let item = rig.speak()
        rig.hear("Aster, add this poster to my calendar", item: item)
        XCTAssertTrue(rig.h.cancels.isEmpty, "no reply yet: nothing to cancel")
        XCTAssertTrue(rig.h.records("conv_interrupt").isEmpty)
        rig.respond("resp_late")
        XCTAssertEqual(rig.cancels(of: "resp_late"), 1, "cancelled as it is created")
        XCTAssertEqual(rig.h.records("capture_reply_cancelled").count, 1)
        rig.finish("resp_late", status: "cancelled")
        rig.respond("resp_later")
        XCTAssertEqual(rig.cancels(of: "resp_later"), 0, "once")
        await rig.h.wait { !rig.h.records("capture_start").isEmpty }
        XCTAssertEqual(rig.h.records("capture_start").count, 1)
    }

    /// cal B1(b)'s analogue: a capture_event call that streamed before the transcript owns the turn (the model already acted,
    /// after the server update): the phone path stays out (no claim, no cancel, no capture of its own).
    func testCaptureToolStreamedFirstKeepsThePhoneOut() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let item = rig.speak()
        rig.respond("resp_t1")
        rig.h.server(.functionCallArgumentsDone(RealtimeFunctionCall(callId: "call_cap", name: CaptureReadRouting.toolName,
                                                                       arguments: "{\"want\":\"calendar\"}", itemId: nil,
                                                                       responseId: "resp_t1")))
        XCTAssertEqual(rig.capture.book.owner(turn: rig.h.conversation.wearerTurnCount), .tool)
        let cancels = rig.h.cancels.count
        rig.hear("Aster, add this poster to my calendar", item: item)
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.h.cancels.count, cancels, "the model's reply stands")
        XCTAssertTrue(rig.h.records("capture_start").isEmpty, "the tool's turn: no capture of the phone's")
        XCTAssertEqual(rig.h.records("capture_intent").last?.data["route"]?.stringValue, "none")
        XCTAssertEqual(rig.h.records("capture_intent").last?.data["why"]?.stringValue, "tool_owned")
    }

    /// B5: with the Add card up, his "Aster, yes" waits for the model's verdict on it (at most 1.2 s); the model's reply to it
    /// starting is the verdict: the add runs, that reply is cancelled once (phone_claim), and "Added." answers his words.
    func testVoiceYesCancelsTheModelReplyOnce() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = rig.poster(timePrinted: false)
        let ask = rig.speak()
        rig.hear("Aster, add this poster to my calendar", item: ask)
        await rig.h.wait { rig.card?.stage == .confirm }
        let yes = rig.speak()
        rig.respond("resp_yes")
        let cancels = rig.h.cancels.count
        rig.hear("Aster, yes", item: yes)
        await rig.h.settle(0.3)
        XCTAssertTrue(rig.writer.writes.isEmpty, "it waits for the model's verdict on the item")
        XCTAssertEqual(rig.h.cancels.count, cancels)
        rig.h.server(.outputTranscriptDelta(responseId: "resp_yes", delta: "Sure, "))
        await rig.h.wait { rig.h.cancels.count > cancels }
        XCTAssertEqual(rig.h.cancels.count, cancels + 1, "the model's reply to it is cancelled once")
        rig.finish("resp_yes", status: "cancelled")   // the server's answer to that cancel
        await rig.h.wait { rig.card?.stage == .added && rig.said(line: "Added.") }
        XCTAssertEqual(rig.writer.writes.count, 1)
        XCTAssertEqual(rig.h.cancels.count, cancels + 1, "once")
        XCTAssertEqual(rig.h.records("conv_interrupt").filter { $0.data["why"]?.stringValue == "phone_claim" }.count, 1)
        XCTAssertEqual(rig.lines.filter { $0.contains("Added.") }.count, 1)
        let command = try XCTUnwrap(rig.h.records("capture_command").last)
        XCTAssertEqual(command.data["command"]?.stringValue, "add")
        XCTAssertEqual(command.data["decision"]?.stringValue, "run")
    }

    /// The c10 fix-up (the skeptic's K2): after a voice "yes" ran (the phone took that turn), the phone's own "Added." line
    /// (its response created with the router's tag: origin phone) is never cut by the claim's late-reply cancel.
    func testAddedAfterAVoiceYesIsNeverCut() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = rig.poster(timePrinted: false)
        let ask = rig.speak()
        rig.hear("Aster, add this poster to my calendar", item: ask)
        await rig.h.wait { rig.card?.stage == .confirm }
        let yes = rig.speak()
        rig.respond("resp_yes")
        let cancels = rig.h.cancels.count
        rig.hear("Aster, yes", item: yes)
        rig.h.server(.outputTranscriptDelta(responseId: "resp_yes", delta: "Sure, "))
        await rig.h.wait { rig.h.cancels.count > cancels }
        rig.finish("resp_yes", status: "cancelled")
        await rig.h.wait { rig.card?.stage == .added && rig.said(line: "Added.") }
        XCTAssertTrue(rig.said(line: "Added."))
        XCTAssertEqual(rig.capture.book.owner(turn: rig.h.conversation.wearerTurnCount), .phone, "precondition: the phone's turn")
        let before = rig.h.cancels.count
        let cut = rig.h.records("capture_reply_cancelled").count
        rig.answerLine(saying: "Added.")
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.h.cancels.count, before, "no cancel for the phone's own line")
        XCTAssertEqual(rig.h.records("capture_reply_cancelled").count, cut, "nor a capture_reply_cancelled")
    }

    /// B5: a short reply that ran before the model's response.created (here "Aster, no", which runs at once): the phone took
    /// that turn too, so the reply created later for its item is cancelled as it is created, once. Cancel discards the card.
    func testAShortReplyThatRanFirstCancelsTheReplyCreatedAfterIt() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = rig.poster(timePrinted: false)
        let ask = rig.speak()
        rig.hear("Aster, add this poster to my calendar", item: ask)
        await rig.h.wait { rig.card?.stage == .confirm }
        let no = rig.speak()
        rig.hear("Aster, no", item: no)
        await rig.h.wait { rig.capture.run == nil }
        XCTAssertEqual(rig.h.records("capture_command").last?.data["command"]?.stringValue, "cancel")
        XCTAssertEqual(rig.h.records("capture_command").last?.data["decision"]?.stringValue, "run")
        XCTAssertNil(rig.card, "cancelled")
        XCTAssertTrue(rig.inbox.items.isEmpty, "Cancel discards")
        rig.respond("resp_no")
        XCTAssertEqual(rig.cancels(of: "resp_no"), 1, "the reply created after it, as it is created")
        rig.finish("resp_no", status: "cancelled")
        rig.respond("resp_no2")
        XCTAssertEqual(rig.cancels(of: "resp_no2"), 0, "once")
        XCTAssertTrue(rig.writer.writes.isEmpty)
    }

    /// The c10 fix-up (the skeptic's first should-fix): a short reply acts only for its own turn. Side talk's "no" (the model
    /// declined it) whose words land after his next turn began is no reply to the card any more, as a late transcript of an
    /// answered turn runs no command: it never cuts the answer to his next question, never claims that turn, and the Add
    /// card stays (on time, within the card's 15 s, C2's gate would have run it).
    func testALateDeclinedShortReplyNeverCutsTheNextAnswer() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = rig.poster(timePrinted: false)
        let ask = rig.speak()
        rig.hear("Aster, add this poster to my calendar", item: ask)
        await rig.h.wait { rig.card?.stage == .confirm }
        let side = rig.speak(addressed: false)
        rig.respond("resp_side")
        rig.decline("resp_side")
        XCTAssertTrue(rig.h.conversation.sideTalkItemIds.contains(side), "precondition: side talk")
        rig.speak()
        rig.respond("resp_next", saying: "Tomorrow is dry, ")
        let cancels = rig.h.cancels.count
        let commands = rig.h.records("capture_command").count
        rig.hear("no", item: side)
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.h.cancels.count, cancels, "the late words never cut his next answer")
        XCTAssertNil(rig.capture.book.owner(turn: rig.h.conversation.wearerTurnCount), "nor claim his next turn")
        XCTAssertEqual(rig.card?.stage, .confirm, "the card stays")
        XCTAssertEqual(rig.h.records("capture_command").count, commands, "no command for an earlier turn's words")
    }

    /// The c10 fix-up (the skeptic's first should-fix, the verdict wait): "Aster, yes" waits for the model's verdict when his
    /// next turn begins. It still runs (addressed, no verdict in 1.2 s), but for its own turn only: the answer to his next
    /// question is never cut, and no turn is claimed for words whose turn is over (the book's one claim stays as it was).
    func testAShortReplyWaitingForItsVerdictNeverCutsANewerTurn() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = rig.poster(timePrinted: false)
        let ask = rig.speak()
        rig.hear("Aster, add this poster to my calendar", item: ask)
        await rig.h.wait { rig.card?.stage == .confirm }
        let yes = rig.speak()
        let yesTurn = rig.h.conversation.wearerTurnCount
        rig.hear("Aster, yes", item: yes)
        XCTAssertTrue(rig.writer.writes.isEmpty, "precondition: it waits for the verdict")
        rig.speak()   // his next turn begins inside the wait
        rig.respond("resp_next", saying: "Tomorrow is dry, ")
        let cancels = rig.h.cancels.count
        await rig.h.wait { rig.writer.writes.count == 1 }
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.writer.writes.count, 1, "his yes still adds")
        XCTAssertEqual(rig.h.records("capture_command").last?.data["decision"]?.stringValue, "run")
        XCTAssertEqual(rig.h.cancels.count, cancels, "the newer answer is never cut")
        XCTAssertNil(rig.capture.book.owner(turn: yesTurn), "no claim for a turn that is over")
    }

    /// M7 at the capture's second check: another camera stopped while the capture's silent permission check ran (after its
    /// first check, before the one after the permission): the 2 s gap is waited out and the capture runs; it is never
    /// refused "too soon" in silence.
    func testACameraStopBetweenTheCapturesChecksStillWaitsOutTheGap() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        let capture = rig.capture
        let stopped = OneStop()
        c.addOns.cameraPermission = { [unowned c] in
            if !stopped.done {
                stopped.done = true
                capture.cameraStoppedAt = c.now
            }
            return .granted
        }
        rig.reader.answer = rig.poster(timePrinted: false)
        let item = rig.speak()
        rig.hear("Aster, add this flyer to my calendar", item: item)
        await rig.h.wait { rig.card?.stage == .confirm }
        XCTAssertTrue(stopped.done, "a camera stopped during its check")
        XCTAssertEqual(rig.card?.stage, .confirm, "it ran")
        XCTAssertTrue(rig.h.records("capture_queued").contains { $0.data["wait"]?.stringValue == "gap" }, "it waited out the gap")
        XCTAssertFalse(rig.h.records("capture_refused").contains { $0.data["reason"]?.stringValue == "too_soon" },
                       "never refused too soon")
    }

    /// B5: an unaddressed "yes" (no name, no follow-up window or Talk) within 15 s of the Add card does nothing at once.
    /// The model's wait_for_user is the verdict: nothing is added (dropped, declined), even for a named "Aster, yes" whose
    /// words came first; with no verdict in 1.2 s an unaddressed yes never adds (no_verdict); with the model answering it, it
    /// was for Aster and the add runs.
    func testUnaddressedYesWaitsForTheVerdict() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = rig.poster(timePrinted: false)
        let ask = rig.speak()
        rig.hear("Aster, add this poster to my calendar", item: ask)
        await rig.h.wait { rig.card?.stage == .confirm }
        let first = rig.speak(addressed: false)
        rig.respond("resp_y1")
        rig.hear("yes", item: first)
        await rig.h.settle(0.3)
        XCTAssertTrue(rig.writer.writes.isEmpty, "no verdict yet: nothing")
        rig.decline("resp_y1")
        await rig.h.wait { rig.h.records("capture_command").last?.data["why"]?.stringValue == "declined" }
        XCTAssertEqual(rig.h.records("capture_command").last?.data["why"]?.stringValue, "declined")
        XCTAssertTrue(rig.writer.writes.isEmpty, "side talk: never added")
        let named = rig.speak(addressed: false)
        rig.respond("resp_yn")
        rig.hear("Aster, yes", item: named)
        await rig.h.settle(0.3)
        XCTAssertTrue(rig.writer.writes.isEmpty, "it waits for the verdict")
        rig.decline("resp_yn")
        await rig.h.settle(1.5)
        XCTAssertEqual(rig.h.records("capture_command").last?.data["why"]?.stringValue, "declined")
        XCTAssertTrue(rig.writer.writes.isEmpty, "a wait_for_user means nothing happens, named or not")
        let second = rig.speak(addressed: false)
        rig.hear("yeah", item: second)
        await rig.h.wait(seconds: 4) { rig.h.records("capture_command").last?.data["why"]?.stringValue == "no_verdict" }
        XCTAssertEqual(rig.h.records("capture_command").last?.data["why"]?.stringValue, "no_verdict")
        XCTAssertTrue(rig.writer.writes.isEmpty, "no verdict in time: an unaddressed yes never adds")
        let third = rig.speak(addressed: false)
        rig.respond("resp_y3")
        rig.hear("yes please", item: third)
        rig.h.server(.outputTranscriptDelta(responseId: "resp_y3", delta: "Okay, "))
        await rig.h.wait { rig.writer.writes.count == 1 }
        XCTAssertEqual(rig.writer.writes.count, 1, "the model answered it: it was for Aster")
    }

    /// B5: a "yes" whose item the model declined before its words landed (the declined path) never adds, named or not, and r2
    /// creates no override for it (it is the phone's command); "cancel" there still takes the card away (it only removes).
    func testDeclinedYesNeverAdds() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = rig.poster(timePrinted: false)
        let ask = rig.speak()
        rig.hear("Aster, add this poster to my calendar", item: ask)
        await rig.h.wait { rig.card?.stage == .confirm }
        let yes = rig.speak()
        rig.respond("resp_d1")
        rig.decline("resp_d1")
        let creates = rig.h.creates.count
        rig.hear("Aster, yes", item: yes)
        await rig.h.settle(2.5)
        XCTAssertTrue(rig.writer.writes.isEmpty, "a declined yes never adds")
        XCTAssertEqual(rig.h.creates.count, creates, "no override create: it is the phone's command")
        XCTAssertTrue(rig.h.records("side_talk_override").isEmpty)
        XCTAssertEqual(rig.h.records("capture_command").last?.data["why"]?.stringValue, "declined")
        XCTAssertEqual(rig.card?.stage, .confirm, "the card stays")
        let no = rig.speak()
        rig.respond("resp_d2")
        rig.decline("resp_d2")
        rig.hear("cancel", item: no)
        await rig.h.wait { rig.capture.run == nil }
        XCTAssertNil(rig.card)
        XCTAssertTrue(rig.writer.writes.isEmpty)
        XCTAssertTrue(rig.inbox.items.isEmpty, "Cancel discards")
        XCTAssertEqual(rig.lastDone(), "cancelled")
    }

    /// B5: the model declined "Aster, add this poster to my calendar" before its words landed: the phone un-declines the
    /// item (no longer side talk, so LookGuard's rule 4 passes) and runs the capture, with no override create (r2 sees a phone
    /// command). The same words without the name, outside a Talk or the follow-up window, stay declined: no capture, no
    /// override.
    func testNamedCaptureInDeclinedItemRunsWithoutOverride() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        let item = rig.speak()
        rig.respond("resp_n1")
        rig.decline("resp_n1")
        XCTAssertTrue(rig.h.conversation.sideTalkItemIds.contains(item), "precondition: declined")
        let creates = rig.h.creates.count
        rig.hear("Aster, add this poster to my calendar", item: item)
        await rig.h.wait { !rig.h.records("capture_start").isEmpty }
        XCTAssertEqual(rig.h.records("capture_start").count, 1)
        XCTAssertFalse(rig.h.conversation.sideTalkItemIds.contains(item), "un-declined")
        XCTAssertEqual(rig.h.records("capture_intent").last?.data["trigger"]?.stringValue, "declined")
        await rig.h.settle(2.5)   // past r2's 2 s wait for the words
        XCTAssertFalse(rig.h.records("capture_refused").contains { $0.data["reason"]?.stringValue == "not_addressed" }, "rule 4 passes")
        XCTAssertEqual(rig.capture.run?.stage, .camera)
        XCTAssertEqual(rig.h.creates.count, creates, "no declined_override create")
        XCTAssertTrue(rig.h.records("side_talk_override").isEmpty)

        let other = await CaptureRig.make()
        defer { other.cleanUp() }
        let quiet = other.speak(addressed: false)
        other.respond("resp_n2")
        other.decline("resp_n2")
        let before = other.h.creates.count
        other.hear("add this poster to my calendar", item: quiet)
        await other.h.settle(2.5)
        XCTAssertTrue(other.h.records("capture_start").isEmpty, "unnamed and declined: the decline stands")
        XCTAssertTrue(other.h.conversation.sideTalkItemIds.contains(quiet))
        XCTAssertEqual(other.h.creates.count, before, "and no override either")
    }

    /// The c10 fix-up (the skeptic's K4), in a real call's timing: the router reports the decline before the words land (r2
    /// waits for them). An unnamed "add this poster to my calendar" (no Talk, no bare "Aster" before, outside the follow-up
    /// window) is side talk r2 lets stand: it is never un-declined, nothing is decided, no photo is taken and no override.
    func testAnUnnamedDeclinedPhraseStaysDeclinedWhenTheRouterReportsFirst() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let quiet = rig.speak(addressed: false)
        rig.respond("resp_q")
        rig.decline("resp_q")
        await rig.h.wait(seconds: 0.5) { false }   // the router's batch runs: toolRouterTurnDeclined
        XCTAssertTrue(rig.h.conversation.sideTalkItemIds.contains(quiet), "precondition: declined")
        XCTAssertTrue(rig.h.conversation.addressingBook.isPending(quiet), "precondition: r2 waits for the words")
        let creates = rig.h.creates.count
        rig.hear("add this poster to my calendar", item: quiet)
        await rig.h.settle(1.0)
        XCTAssertTrue(rig.h.records("capture_intent").isEmpty, "\(rig.h.records("capture_intent").map(\.data))")
        XCTAssertTrue(rig.h.records("capture_start").isEmpty, "no photo for side talk")
        XCTAssertTrue(rig.camera.takes.isEmpty)
        XCTAssertTrue(rig.h.conversation.sideTalkItemIds.contains(quiet), "still declined")
        XCTAssertEqual(rig.h.creates.count, creates, "and no override")
    }

    /// The c10 fix-up (the skeptic's K5a), in a real call's timing: the router reports the decline of a named "Aster, add
    /// this poster to my calendar" before its words land. The phone takes the item (un-declined, one capture), and r2, which
    /// decides as the words land, sees the phone's command: it never answers the turn after all (no side_talk_override, no
    /// override create), so no model reply runs alongside the capture.
    func testADeclineReportedBeforeTheWordsGetsNoOverride() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        let item = rig.speak()
        rig.respond("resp_n1")
        rig.decline("resp_n1")
        await rig.h.wait(seconds: 0.5) { false }   // the router's batch runs: toolRouterTurnDeclined
        XCTAssertTrue(rig.h.conversation.addressingBook.isPending(item), "precondition: r2 waits for the words")
        let creates = rig.h.creates.count
        rig.hear("Aster, add this poster to my calendar", item: item)
        await rig.h.wait { !rig.h.records("capture_start").isEmpty }
        await rig.h.settle(2.5)   // past r2's 2 s wait for the words
        XCTAssertEqual(rig.h.records("capture_start").count, 1)
        XCTAssertFalse(rig.h.conversation.sideTalkItemIds.contains(item), "un-declined")
        XCTAssertEqual(rig.capture.run?.stage, .camera)
        XCTAssertTrue(rig.h.records("side_talk_override").isEmpty, "\(rig.h.records("side_talk_override").map(\.data))")
        XCTAssertEqual(rig.h.creates.count, creates, "no declined_override create")
    }

    /// M17: at the claim the model is told, title-free, that the phone is adding what he is looking at and will confirm on
    /// the lens: before anything was read, with nothing of his words in it.
    func testModelToldAtClaimNoTitle() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        let item = rig.speak()
        rig.hear("Aster, remind me about this flyer for Friday", item: item)
        await rig.h.wait { rig.h.injected.contains(CaptureMessage.claimNote(want: .reminder)) }
        let notes = rig.h.injected.filter { $0.hasPrefix(CaptureMessage.notePrefix) }
        XCTAssertEqual(notes, [CaptureMessage.claimNote(want: .reminder)], "one note, at the claim")
        XCTAssertTrue(rig.reader.reads.isEmpty, "before anything was read")
        XCTAssertFalse(notes.joined().lowercased().contains("flyer") || notes.joined().lowercased().contains("friday"),
                       "nothing of his words: \(notes)")
        XCTAssertEqual(rig.capture.run?.want, .reminder)
        XCTAssertEqual(rig.capture.run?.dayWords, "friday", "his day words go with the run")
    }

    /// cal B2's analogue (design §8): while this turn's capture card is up, a model show_card of any kind (choices too) is not
    /// sent and the model is told why; a later turn's card is not the capture's to keep.
    func testCaptureCardIsNotReplacedByAModelCardThisTurn() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = rig.poster(timePrinted: false)
        let item = rig.speak()
        rig.hear("Aster, add this poster to my calendar", item: item)
        await rig.h.wait { rig.card?.stage == .confirm }
        let addId = try XCTUnwrap(rig.cardId)
        for json in ["{\"kind\":\"fact\",\"title\":\"10:00\",\"label\":\"Hackathon start\"}",
                     "{\"kind\":\"answer\",\"title\":\"Saturday\",\"lines\":[\"Shoreditch Town Hall\"]}",
                     "{\"kind\":\"choices\",\"title\":\"Which calendar?\",\"options\":[\"Home\",\"Work\"]}"] {
            let args = try XCTUnwrap(ToolRouter.decodeCard(json))
            let result = await rig.h.conversation.toolRouterPresentCard(args, callId: "call_" + args.kind)
            XCTAssertFalse(result.sent, json)
            XCTAssertEqual(result.reason, .duplicate, json)
            XCTAssertEqual(result.note, CaptureMessage.keptNote, json)
        }
        XCTAssertEqual(rig.cardId, addId, "the Add card stays")
        XCTAssertEqual(rig.h.records("capture_kept").count, 3)
        XCTAssertEqual(CaptureMessage.keptNote, "An Add card is on the lens; don't call show_card for it.")
        rig.speak()
        let later = try XCTUnwrap(ToolRouter.decodeCard("{\"kind\":\"answer\",\"title\":\"Dry\",\"lines\":[\"Twelve degrees\"]}"))
        let shown = await rig.h.conversation.toolRouterPresentCard(later, callId: "call_later")
        XCTAssertNotEqual(shown.note, CaptureMessage.keptNote, "a later turn's card is not kept off")
        XCTAssertEqual(rig.h.records("capture_kept").count, 3)
    }

    /// cal m19's analogue: no spoken-number card goes over the capture's card: the model's own reply in the capture's turn
    /// (its cancel came too late) and the capture's own line (voice_cmd:capture, in a turn the capture does not own) are
    /// held, and card_fallback says why (reason capture).
    func testNoSpokenNumberCardAfterACaptureLine() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        var x = rig.h.conversation.experience
        x.flagCardFallback = true
        rig.h.conversation.experience = x
        rig.reader.answer = rig.poster(timePrinted: false)
        let item = rig.speak()
        rig.hear("Aster, add this poster to my calendar", item: item)
        await rig.h.wait { rig.card?.stage == .confirm }
        let addId = try XCTUnwrap(rig.cardId)
        rig.respond("resp_num")
        rig.h.server(.outputTranscriptDelta(responseId: "resp_num", delta: "It starts at 10:00 on the 31st."))
        rig.finish("resp_num")
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.cardId, addId, "no number card over the Add card")
        let held = try XCTUnwrap(rig.h.records("card_fallback").last)
        XCTAssertEqual(held.data["reason"]?.stringValue, "capture")
        XCTAssertEqual(held.data["built"]?.boolValue, false)
        // The capture's own line, in a turn it does not own: his voice yes ran (C8's seam), "Added." goes out.
        rig.nextTurn("Aster, yes")
        rig.h.conversation.captureDecision(.add, frameId: nil, source: .voice, gate: .run)
        await rig.h.wait { rig.card?.stage == .added && rig.said(line: "Added.") }
        let addedId = try XCTUnwrap(rig.cardId)
        let fallbacks = rig.h.records("card_fallback").count
        rig.answerLine(saying: "Added at 10:00.")
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.cardId, addedId, "no number card over the Added card")
        XCTAssertEqual(rig.h.records("card_fallback").count, fallbacks + 1)
        XCTAssertEqual(rig.h.records("card_fallback").last?.data["reason"]?.stringValue, "capture")
    }

    /// B2: right after a dated answer, a bare "add that to my calendar" may mean that answer: it goes to the model (no photo,
    /// no claim, no cancel), and the context block's capability line tells the model it can't add something said in the
    /// conversation yet. A named thing in view is still the phone's; with Add from camera off there is no line.
    func testThatAfterADatedAnswerGoesToTheModel() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        var x = rig.h.conversation.experience
        x.personalUse = true
        x.cameraPersonalOverride = true
        rig.h.conversation.experience = x
        let line = try XCTUnwrap(CaptureMessage.capabilityLine(captureOn: true, seeingOn: true, capturePinned: false))
        XCTAssertEqual(rig.h.conversation.buildContext().capabilityLines, [line])
        XCTAssertTrue(rig.h.conversation.buildContext().render().contains("say you can't add that yet"))
        let question = rig.speak()
        rig.respond("resp_a", saying: "The hackathon is on Saturday 31 October at 10.")
        rig.h.server(.outputTranscriptDone(responseId: "resp_a", transcript: "The hackathon is on Saturday 31 October at 10."))
        rig.finish("resp_a")
        rig.hear("When is the hackathon?", item: question)
        let item = rig.speak()
        rig.respond("resp_b")
        let cancels = rig.h.cancels.count
        rig.hear("Aster, add that to my calendar", item: item)
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.h.cancels.count, cancels, "the model answers it")
        XCTAssertTrue(rig.camera.takes.isEmpty, "no photo")
        XCTAssertTrue(rig.h.records("capture_start").isEmpty)
        let intent = try XCTUnwrap(rig.h.records("capture_intent").last)
        XCTAssertEqual(intent.data["route"]?.stringValue, "model")
        XCTAssertEqual(intent.data["why"]?.stringValue, "dated_answer")
        XCTAssertNil(rig.capture.book.owner(turn: rig.h.conversation.wearerTurnCount))
        rig.finish("resp_b")
        let poster = rig.speak()
        rig.hear("Aster, add this poster to my calendar", item: poster)
        await rig.h.wait { !rig.h.records("capture_start").isEmpty }
        XCTAssertEqual(rig.h.records("capture_intent").last?.data["route"]?.stringValue, "phone", "a thing in view: a photo")
        rig.settings.on = false
        XCTAssertEqual(rig.h.conversation.buildContext().capabilityLines, [], "off: no line")
    }

    /// The phone-intent chain's claim query (fast-answers' exclusion list) names the capture for its phrases while Add from
    /// camera is on, and never while it is off; an in-front-of-me form is a voice command first (.look), as the chain asks.
    func testTheClaimQueryNamesTheCaptureOnlyWhileItIsOn() async {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        XCTAssertEqual(c.phoneIntentClaimant(of: "Aster, add this poster to my calendar"), .entry(.capture))
        XCTAssertEqual(c.phoneIntentClaimant(of: "Remind me about this flyer"), .entry(.capture))
        XCTAssertEqual(c.phoneIntentClaimant(of: "Aster, add what's in front of me to my calendar"), .voiceCommand)
        XCTAssertNil(c.phoneIntentClaimant(of: "Add it to my calendar"), "the model's")
        XCTAssertEqual(c.phoneIntentClaimant(of: "Pull up my calendar"), .entry(.calendar))
        rig.settings.on = false
        XCTAssertNil(c.phoneIntentClaimant(of: "Aster, add this poster to my calendar"), "off: no capture")
    }

    /// m20: "stop" stops a capture in its camera stage, or while its own card is the lens's and Aster is silent; a "stop" said
    /// over another answer is that answer's (the card and the read stay). "Cancel" (the voice command, with no capture card
    /// to answer) stops the camera stage the same way.
    func testVoiceStopStopsOnlyTheCameraStageOrItsOwnCardWhileSilent() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        let first = rig.speak()
        rig.hear("Aster, add this poster to my calendar", item: first)
        await rig.h.wait { rig.capture.run?.stage == .camera }
        let stop = rig.speak()
        rig.hear("Aster, stop", item: stop)
        await rig.h.wait { rig.capture.run == nil }
        XCTAssertEqual(rig.lastDone(), "cancelled")
        XCTAssertEqual(rig.h.records("capture_done").last?.data["why"]?.stringValue, "voice_stop")
        rig.camera.hold = false
        rig.reader.answer = rig.poster(timePrinted: false)
        let second = rig.speak()
        rig.hear("Aster, add this flyer to my calendar", item: second)
        await rig.h.wait { rig.card?.stage == .confirm }
        // The c10 fix-up (the skeptic's K6a): Aster audible as his words land, not talked over (it began after his speech
        // started; his words were not addressed, so the lens keeps its card through that audio): the stop is that audio's
        // and the Add card stays.
        let during = rig.speak(addressed: false)
        rig.h.realtime.debugPlayoutActiveForTests = true
        rig.h.conversation.playoutChanged(active: true, monoNs: 0)
        XCTAssertTrue(rig.h.conversation.asterSpeaking, "precondition: Aster is speaking")
        XCTAssertNotEqual(rig.h.conversation.addressingBook.turn(during)?.talkedOver, true, "precondition: not talked over")
        XCTAssertEqual(rig.card?.stage, .confirm, "precondition: the lens kept the Add card")
        rig.hear("stop", item: during)
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.card?.stage, .confirm, "said while Aster spoke: the Add card stays")
        XCTAssertEqual(rig.capture.run?.stage, .deciding)
        rig.h.realtime.debugPlayoutActiveForTests = false
        rig.h.conversation.playoutChanged(active: false, monoNs: 0)
        await rig.h.wait(seconds: 3) { !rig.h.conversation.asterSpeaking }
        XCTAssertFalse(rig.h.conversation.asterSpeaking, "precondition: Aster silent again")
        rig.speak()
        rig.respond("resp_w", saying: "Tomorrow is dry and twelve degrees, ")
        let over = rig.speak()
        rig.hear("stop", item: over)
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.card?.stage, .confirm, "said over another answer: the Add card stays")
        XCTAssertEqual(rig.capture.run?.stage, .deciding)
        rig.finish("resp_w", status: "cancelled")
        let quiet = rig.speak()
        rig.hear("stop", item: quiet)
        await rig.h.wait { rig.capture.run == nil }
        XCTAssertNil(rig.card, "Aster silent, its own card: stopped")
        XCTAssertTrue(rig.writer.writes.isEmpty)
        XCTAssertTrue(rig.inbox.items.isEmpty, "stopped, not parked")
        XCTAssertEqual(rig.h.records("capture_done").last?.data["why"]?.stringValue, "voice_stop")
        rig.camera.hold = true
        let third = rig.speak()
        rig.hear("Aster, add this letter to my calendar", item: third)
        await rig.h.wait { rig.capture.run?.stage == .camera }
        let running = try XCTUnwrap(rig.capture.run?.id)
        let cancel = rig.speak()
        rig.hear("Aster, cancel", item: cancel)
        await rig.h.wait { rig.capture.run == nil }
        // The c10 fix-up (the skeptic's K7): this capture's own end, never the earlier one's "cancelled".
        XCTAssertNil(rig.capture.run, "cancel stops the camera stage too")
        let own = rig.h.records("capture_done").filter { $0.data["id"]?.stringValue == running }
        XCTAssertEqual(own.count, 1, "its own capture_done")
        XCTAssertEqual(own.first?.data["outcome"]?.stringValue, "cancelled")
        XCTAssertEqual(own.first?.data["why"]?.stringValue, "voice_stop")
    }

    /// The c10 fix-up (the skeptic's second should-fix): a "stop" (or "quiet", "enough", "hush", "never mind") takes the
    /// capture's own card down only as C2's gate lets a "cancel" (the name, the policy's address, or within 15 s of the Add
    /// card's send) and never for words the model declined; said to someone else it keeps the card and its item. The reading
    /// card asks nothing: there only the address stops the read.
    func testAStopTakesTheCaptureCardOnlyAsC2sCancelRuleAllows() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = rig.poster(timePrinted: false)
        let ask = rig.speak()
        rig.hear("Aster, add this poster to my calendar", item: ask)
        await rig.h.wait { rig.card?.stage == .confirm }
        // Unaddressed (no name, no follow-up window or Talk) past the card's 15 s: the card stays, as C2's gate keeps it for
        // a "cancel" there.
        rig.capture.run?.cardSentAt = rig.h.conversation.now - 16
        let late = rig.speak(addressed: false)
        rig.hear("stop", item: late)
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.card?.stage, .confirm, "an unaddressed stop past the card's 15 s: the card stays")
        let lateCancel = rig.speak(addressed: false)
        rig.hear("cancel", item: lateCancel)
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.card?.stage, .confirm, "as for a cancel there")
        // Declined by the model, within the card's 15 s: the card and its item stay.
        rig.capture.run?.cardSentAt = rig.h.conversation.now - 5
        let side = rig.speak(addressed: false)
        rig.respond("resp_side")
        rig.decline("resp_side")
        XCTAssertTrue(rig.h.conversation.sideTalkItemIds.contains(side), "precondition: side talk")
        rig.hear("stop", item: side)
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.card?.stage, .confirm, "a declined stop: the card stays")
        XCTAssertNotNil(rig.capture.run, "its item is not discarded")
        // Within the card's 15 s, not declined: the card goes, as a "no" would.
        let near = rig.speak(addressed: false)
        rig.hear("stop", item: near)
        await rig.h.wait { rig.capture.run == nil }
        XCTAssertNil(rig.card, "within the card's 15 s: stopped")
        XCTAssertEqual(rig.h.records("capture_done").last?.data["why"]?.stringValue, "voice_stop")
        XCTAssertTrue(rig.inbox.items.isEmpty, "stopped, not parked")
        XCTAssertTrue(rig.writer.writes.isEmpty)
        // The name, past the card's 15 s: the card goes.
        let again = rig.speak()
        rig.hear("Aster, add this flyer to my calendar", item: again)
        await rig.h.wait { rig.card?.stage == .confirm }
        rig.capture.run?.cardSentAt = rig.h.conversation.now - 16
        let named = rig.speak(addressed: false)
        rig.hear("Aster, stop", item: named)
        await rig.h.wait { rig.capture.run == nil }
        XCTAssertNil(rig.card, "named: stopped")
        // The reading card: an unaddressed stop keeps the read; the name stops it.
        rig.reader.hold = true
        let third = rig.speak()
        rig.hear("Aster, add this letter to my calendar", item: third)
        await rig.h.wait { rig.capture.run?.stage == .reading && rig.card?.stage == .reading }
        XCTAssertEqual(rig.card?.stage, .reading, "precondition: the reading card")
        let quiet = rig.speak(addressed: false)
        rig.hear("stop", item: quiet)
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.capture.run?.stage, .reading, "an unaddressed stop: the read goes on")
        let stop = rig.speak(addressed: false)
        rig.hear("Aster, stop", item: stop)
        await rig.h.wait { rig.capture.run == nil }
        XCTAssertNil(rig.capture.run, "named: the read is dropped")
        XCTAssertEqual(rig.h.records("capture_done").last?.data["why"]?.stringValue, "voice_stop")
    }

    /// With Add from camera off (the default) nothing of C10 runs and every path is today's: a capture phrase claims nothing
    /// and cancels nothing (the model answers it; not even capture_intent is logged), "add what's in front of me" runs the
    /// look command as before (the Meta AI flow), a declined named phrase gets r2's override as before, the claim query names
    /// no capture and the context block has no capability line.
    func testWithAddFromCameraOffTheVoicePathIsTodays() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.settings.on = false
        var x = rig.h.conversation.experience
        x.personalUse = true
        x.cameraPersonalOverride = true
        rig.h.conversation.experience = x
        let first = rig.speak()
        rig.respond("resp_o1", saying: "I can't ")
        rig.hear("Aster, add this poster to my calendar", item: first)
        await rig.h.settle(0.3)
        XCTAssertTrue(rig.h.cancels.isEmpty, "the model's reply stands")
        XCTAssertTrue(rig.h.records("capture_intent").isEmpty, "nothing of it runs, not even its log")
        XCTAssertTrue(rig.h.records("conv_interrupt").isEmpty)
        XCTAssertNil(rig.capture.book.owner(turn: rig.h.conversation.wearerTurnCount))
        XCTAssertEqual(rig.h.conversation.buildContext().capabilityLines, [])
        XCTAssertNil(rig.h.conversation.phoneIntentClaimant(of: "Aster, add this poster to my calendar"))
        rig.finish("resp_o1")
        let second = rig.speak()
        rig.hear("Aster, add what's in front of me to my calendar", item: second)
        XCTAssertFalse(rig.h.records("camera_perm_flow").isEmpty, "today's look command ran (the Meta AI flow's start)")
        XCTAssertFalse(rig.h.records("voice_cmd").contains { $0.data["skipped"] != nil })
        let third = rig.speak()
        rig.respond("resp_o3")
        rig.decline("resp_o3")
        rig.hear("Aster, add this poster to my calendar", item: third)
        await rig.h.wait { !rig.h.records("side_talk_override").isEmpty }
        XCTAssertEqual(rig.h.records("side_talk_override").count, 1, "r2's override, as today")
        XCTAssertTrue(rig.h.records("capture_start").isEmpty)
        XCTAssertTrue(rig.camera.takes.isEmpty)
        XCTAssertTrue(rig.writer.writes.isEmpty)
    }

    /// The "save …" forms (backend-compat#0's re-test): in a camera-on session the server steers "save this/that" to
    /// look(purpose: remember); "Aster, save this event", "Aster, save the date" and "Aster, save this to my calendar" are the
    /// capture's (claimed at the transcript), and the model's Remember look for that turn is refused busy in silence (no
    /// create, no "I can't save photos" line): one capture answers each.
    func testSaveFormsAreTheCapturesAndTheirRememberLookIsSilent() async throws {
        for words in ["Aster, save this event", "Aster, save the date", "Aster, save this to my calendar"] {
            let rig = await CaptureRig.make()
            defer { rig.cleanUp() }
            rig.camera.hold = true
            let item = rig.speak()
            rig.respond("resp_s")
            rig.hear(words, item: item)
            await rig.h.wait { !rig.h.records("capture_start").isEmpty }
            XCTAssertEqual(rig.h.records("capture_intent").last?.data["route"]?.stringValue, "phone", words)
            let creates = rig.h.creates.count
            let remember = RealtimeFunctionCall(callId: "call_rem", name: "look", arguments: "{\"purpose\":\"remember\"}",
                                                itemId: nil, responseId: "resp_s")
            let dispatch = await rig.h.conversation.toolRouterLook(remember, origin: .wearerVoice)
            XCTAssertFalse(dispatch.started, words)
            XCTAssertFalse(dispatch.speak, "no response for it: \(words)")
            XCTAssertEqual(rig.h.creates.count, creates, words)
            XCTAssertEqual(rig.camera.takes.count, 1, "one camera: \(words)")
        }
    }

    /// Critique B5 at the other timing: the transcript came first and the phone took the turn, then the model's quick
    /// wait_for_user completed (the claim's cancel came too late). Words r2 would answer after all (here the name) keep the
    /// claim: the turn is not side talk and the capture's camera stage is not withdrawn. Without the name (the follow-up
    /// window only) the decline stands, as C8's late-verdict rule says.
    func testNamedClaimOutlivesALateDecline() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        let item = rig.speak()
        rig.respond("resp_r1")
        rig.hear("Aster, add this poster to my calendar", item: item)
        rig.decline("resp_r1")
        await rig.h.wait { rig.capture.run?.stage == .camera }
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.capture.run?.stage, .camera, "not withdrawn")
        XCTAssertFalse(rig.h.conversation.sideTalkItemIds.contains(item), "not side talk")
        XCTAssertEqual(rig.h.records("capture_claim_kept").count, 1)

        let other = await CaptureRig.make()
        defer { other.cleanUp() }
        other.camera.hold = true
        let window = other.speak()
        other.respond("resp_r2")
        other.hear("add this poster to my calendar", item: window)
        XCTAssertEqual(other.capture.book.owner(turn: other.h.conversation.wearerTurnCount), .phone, "the follow-up window: claimed")
        other.decline("resp_r2")
        await other.h.wait { other.capture.run == nil && other.capture.queued == nil }
        await other.h.settle(0.3)
        XCTAssertNil(other.capture.run, "the decline stands: withdrawn")
        XCTAssertTrue(other.h.conversation.sideTalkItemIds.contains(window))
        XCTAssertTrue(other.h.records("capture_claim_kept").isEmpty)
    }

    /// Critique M8 through the controller: the capture's outcome reaches RECENT CONVERSATION's log, title-free, under the
    /// phrase's turn; a voice Undo adds "removed again"; nothing is logged off the record.
    func testTheOutcomeReachesRecentConversation() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.answer = rig.poster()
        let item = rig.speak()
        rig.hear("Aster, add this poster to my calendar", item: item)
        await rig.h.wait { rig.card?.stage == .added }
        func outcomes() -> [RecentEntry] {
            rig.h.conversation.recentContext.log.entries.filter { $0.tool == CaptureRecent.tool(.calendar) }
        }
        await rig.h.wait { !outcomes().isEmpty }
        let added = try XCTUnwrap(outcomes().first)
        XCTAssertEqual(added.kind, .ask)
        XCTAssertTrue(added.text.hasPrefix("added "), added.text)
        XCTAssertTrue(added.started)
        XCTAssertEqual(added.turn, rig.h.conversation.recentContext.log.turn, "under the phrase's turn")
        for detail in ["Northbridge", "Hackathon", "Shoreditch"] { XCTAssertFalse(added.text.contains(detail), detail) }
        let undo = rig.speak()
        rig.hear("Aster, undo", item: undo)
        await rig.h.wait { rig.writer.removes.count == 1 }
        await rig.h.wait { outcomes().count == 2 }
        XCTAssertEqual(outcomes().last?.text, CaptureRecent.text(.removed, want: .calendar))
        XCTAssertEqual(outcomes().last?.turn, added.turn, "under the ask's turn too")
        rig.h.conversation.setOffRecord(true)
        let after = rig.speak()
        rig.hear("Aster, add this flyer to my calendar", item: after)
        await rig.h.wait { rig.h.records("capture_done").count >= 2 }
        await rig.h.settle(0.5)
        XCTAssertTrue(outcomes().count <= 2, "nothing off the record")
    }

    /// The c10 fix-up (the skeptic's nit): his capture phrase reaches History once, however the turn was addressed. Named
    /// outside the follow-up window, the phone claims before the model's reply makes a sound (nothing else marks the turn
    /// addressed then); un-declined on r2's declined path, the line is kept as r2's own override keeps it.
    func testTheNamedPhraseReachesHistory() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        let item = rig.speak(addressed: false)
        rig.respond("resp_h")
        rig.hear("Aster, add this poster to my calendar", item: item)
        await rig.h.wait { !rig.h.records("capture_start").isEmpty }
        rig.finish("resp_h", status: "cancelled")
        await rig.h.settle(0.3)
        let lines = rig.history.current?.lines.map(\.text) ?? []
        XCTAssertEqual(lines.filter { $0.contains("add this poster") }.count, 1, "\(lines)")

        let other = await CaptureRig.make()
        defer { other.cleanUp() }
        other.camera.hold = true
        let declined = other.speak(addressed: false)
        other.respond("resp_d")
        other.decline("resp_d")
        XCTAssertTrue(other.h.conversation.sideTalkItemIds.contains(declined), "precondition: declined")
        other.hear("Aster, add this flyer to my calendar", item: declined)
        await other.h.wait { !other.h.records("capture_start").isEmpty }
        await other.h.settle(0.3)
        let kept = other.history.current?.lines.map(\.text) ?? []
        XCTAssertEqual(kept.filter { $0.contains("add this flyer") }.count, 1, "\(kept)")
    }

    // MARK: - C11: the capture_event tool path (dormant until the server pins the tool: C13 behind ASTER_CAPTURE_TOOL)

    /// The transcript came first and the phone took the turn (C10); the model's capture_event call for that turn still
    /// completed (the claim's cancel came too late): it is answered "started by the phone", silently: no response.create,
    /// no second capture, one photo.
    func testToolAfterPhoneClaimIsSilent() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        let item = rig.speak()
        rig.hear("Aster, add this poster to my calendar", item: item)
        XCTAssertEqual(rig.capture.book.owner(turn: rig.h.conversation.wearerTurnCount), .phone, "precondition: the phone's turn")
        await rig.h.wait { !rig.h.records("capture_start").isEmpty }
        rig.respond("resp_tc")
        let creates = rig.h.creates.count
        rig.modelCalls(#"{"want":"calendar"}"#, response: "resp_tc")
        await rig.h.wait { rig.output("call_cap") != nil }
        XCTAssertEqual(rig.output("call_cap"), CaptureMessage.startedByPhoneOutput.encodedString())
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.h.creates.count, creates, "no response.create")
        XCTAssertEqual(rig.capture.book.owner(turn: rig.h.conversation.wearerTurnCount), .phone, "still the phone's turn")
        XCTAssertEqual(rig.h.records("capture_start").count, 1, "one capture")
        XCTAssertEqual(rig.camera.takes.count, 1, "one photo")
        XCTAssertEqual(rig.h.records("capture_tool").last?.data["step"]?.stringValue, "started_by_phone")
    }

    /// After the server update a paraphrase the phone's parser misses is the model's: its capture_event call owns the turn
    /// (the phone path stays out), starts one capture of origin tool (Looking, one photo) and is answered "started" with no
    /// response.create; that output told the model, so no claim note is injected. The card follows as for any capture, and a
    /// second call in the same turn starts nothing.
    func testToolStartsTheCaptureAndAsksForNoResponse() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let words = "pop this flyer in the diary would you"
        XCTAssertNil(CaptureVoice.parse(words), "precondition: a paraphrase the parser misses")
        rig.reader.answer = rig.poster()
        rig.camera.hold = true
        let item = rig.speak()
        rig.respond("resp_t")
        rig.hear(words, item: item)
        XCTAssertNil(rig.capture.book.owner(turn: rig.h.conversation.wearerTurnCount), "the phone path does not take it")
        let creates = rig.h.creates.count
        rig.modelCalls(#"{"want":"calendar"}"#, response: "resp_t")
        await rig.h.wait { rig.output("call_cap") != nil }
        XCTAssertEqual(rig.output("call_cap"), CaptureMessage.startedOutput.encodedString())
        XCTAssertEqual(rig.capture.book.owner(turn: rig.h.conversation.wearerTurnCount), .tool)
        let start = try XCTUnwrap(rig.h.records("capture_start").last)
        XCTAssertEqual(start.data["origin"]?.stringValue, "tool")
        await rig.h.wait { rig.h.conversation.voiceState == .looking(topic: "") }
        XCTAssertEqual(rig.h.conversation.voiceState, .looking(topic: ""), "the capture's camera stage")
        XCTAssertFalse(rig.h.injected.contains(CaptureMessage.claimNote(want: .calendar)), "the tool's output told the model")
        rig.camera.hold = false
        await rig.h.wait { rig.card?.stage == .added }
        XCTAssertEqual(rig.writer.writes.count, 1)
        XCTAssertEqual(rig.camera.takes.count, 1)
        XCTAssertEqual(rig.h.creates.count, creates, "no response.create: the lens answers")
        rig.respond("resp_t2")
        rig.modelCalls(#"{"want":"calendar"}"#, response: "resp_t2", call: "call_cap2")
        await rig.h.wait { rig.output("call_cap2") != nil }
        XCTAssertEqual(rig.output("call_cap2"), CaptureMessage.alreadyStartedOutput.encodedString())
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.h.records("capture_start").count, 1, "one capture per turn")
        XCTAssertEqual(rig.camera.takes.count, 1)
        XCTAssertEqual(rig.h.creates.count, creates)
    }

    /// Critique B2 on the tool path: right after a dated answer, "add that to my calendar" may mean that answer. The model's
    /// capture_event with source camera is refused no_photo_needed: no camera, no capture, and a response.create so the model
    /// can try again with source words; that second call (in the response the phone created for the output) adds the event
    /// it names, with no photo.
    func testToolCallWithoutVisualReferentNeverOpensCamera() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        rig.afterADatedAnswer()
        let item = rig.speak()
        rig.respond("resp_b")
        rig.hear("Aster, add that to my calendar", item: item)
        XCTAssertEqual(rig.h.records("capture_intent").last?.data["route"]?.stringValue, "model", "precondition: B2's model route")
        let creates = rig.h.creates.count
        rig.modelCalls(#"{"want":"calendar","source":"camera"}"#, response: "resp_b")
        await rig.h.wait { rig.output("call_cap") != nil }
        XCTAssertEqual(rig.output("call_cap"), CaptureMessage.noPhotoNeededOutput.encodedString())
        await rig.h.wait { rig.h.creates.count > creates }
        XCTAssertEqual(rig.h.creates.count, creates + 1, "the model may call again with source words")
        XCTAssertTrue(rig.camera.takes.isEmpty, "no camera")
        XCTAssertTrue(rig.h.records("capture_start").isEmpty)
        XCTAssertNil(rig.capture.run)
        // The model's second try, in the response the phone created for that output: the event it names, from words.
        rig.respond("resp_c")
        let day = rig.today.adding(days: 10)
        rig.modelCalls(#"{"want":"calendar","source":"words","title":"Hackathon","day":"\#(day.iso)","time":"10:00"}"#,
                       response: "resp_c", call: "call_words")
        await rig.h.wait { rig.card?.stage == .added }
        XCTAssertEqual(rig.output("call_words"), CaptureMessage.startedWordsOutput.encodedString())
        XCTAssertEqual(rig.writer.writes.first?.title, "Hackathon")
        XCTAssertEqual(rig.writer.writes.first?.day, day)
        XCTAssertTrue(rig.camera.takes.isEmpty, "still no camera")
        XCTAssertTrue(rig.reader.reads.isEmpty, "nothing read")
    }

    /// One second try per ask: after "no photo needed", the response the phone created for that output may call capture_event
    /// once more; called with a photo again, it is refused no_photo_needed again (the model answers), and a third call is not
    /// his ask any more (refused not_user_turn, silently, no response.create): a model that keeps calling never loops. No
    /// camera at any point.
    func testTheModelGetsOneSecondTryPerAsk() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        rig.afterADatedAnswer()
        let item = rig.speak()
        rig.respond("resp_1")
        rig.hear("Aster, add that to my calendar", item: item)
        var creates = rig.h.creates.count
        rig.modelCalls(#"{"want":"calendar"}"#, response: "resp_1", call: "call_1")
        await rig.h.wait { rig.output("call_1") != nil && rig.h.creates.count > creates }
        XCTAssertEqual(rig.output("call_1"), CaptureMessage.noPhotoNeededOutput.encodedString())
        rig.respond("resp_2")
        creates = rig.h.creates.count
        rig.modelCalls(#"{"want":"calendar","source":"camera"}"#, response: "resp_2", call: "call_2")
        await rig.h.wait { rig.output("call_2") != nil && rig.h.creates.count > creates }
        XCTAssertEqual(rig.output("call_2"), CaptureMessage.noPhotoNeededOutput.encodedString(), "the second try, answered")
        XCTAssertEqual(rig.h.creates.count, creates + 1, "the model says why")
        rig.respond("resp_3")
        creates = rig.h.creates.count
        rig.modelCalls(#"{"want":"calendar","source":"camera"}"#, response: "resp_3", call: "call_3")
        await rig.h.wait { rig.output("call_3") != nil }
        XCTAssertEqual(rig.output("call_3"), CaptureMessage.refusedOutput(.look(.notUserTurn)).encodedString(), "no third try")
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.h.creates.count, creates, "silent: the loop ends")
        XCTAssertTrue(rig.camera.takes.isEmpty, "no camera")
        XCTAssertTrue(rig.h.records("capture_start").isEmpty)
    }

    /// CAP-2's default: "remind me to call Mum at 5 tomorrow" names no photo. The model's capture_event with source words, its
    /// title, day and time goes through the photo's own rules from the plan on: with a day it goes in at once (CAP-1), the
    /// Added card with Undo, due at the time he said; the vault note says it came from what he said, the model's note names
    /// no photo, History and RECENT CONVERSATION get it; no camera, no read, no response.create. Undo removes it.
    func testWordsSourceWithADayAddsAtOnceWithUndo() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let item = rig.speak()
        rig.respond("resp_w")
        rig.hear("Aster, remind me to call Mum at 5 tomorrow", item: item)
        XCTAssertNil(rig.capture.book.owner(turn: rig.h.conversation.wearerTurnCount), "precondition: not a capture phrase")
        let creates = rig.h.creates.count
        rig.modelCalls(#"{"want":"reminder","source":"words","title":"Call Mum","day":"tomorrow","time":"5pm"}"#, response: "resp_w")
        await rig.h.wait { rig.card?.stage == .added }
        XCTAssertEqual(rig.output("call_cap"), CaptureMessage.startedWordsOutput.encodedString())
        XCTAssertTrue(rig.camera.takes.isEmpty, "no camera")
        XCTAssertTrue(rig.reader.reads.isEmpty, "nothing read")
        XCTAssertNotEqual(rig.h.conversation.voiceState, .looking(topic: ""), "never Looking")
        let write = try XCTUnwrap(rig.writer.writes.first)
        XCTAssertEqual(rig.writer.writes.count, 1)
        XCTAssertEqual(write.want, .reminder)
        XCTAssertEqual(write.title, "Call Mum")
        XCTAssertEqual(write.day, rig.today.adding(days: 1))
        XCTAssertEqual(write.due?.minutes, 1020, "due at the time he said")
        XCTAssertTrue(write.notes.hasPrefix("Due 17:00. Added by Aster from what you said, "), write.notes)
        XCTAssertEqual(rig.h.lens.mirror?.frame.rail?.secondary, .undo, "with Undo")
        await rig.h.wait { rig.history.current?.cards.contains { $0.kind == "capture" } == true }
        XCTAssertEqual(rig.notes.count, 1)
        XCTAssertTrue(rig.notes.first?.hasSuffix("(from what you said).") == true, "\(rig.notes)")
        let note = try XCTUnwrap(rig.h.injected.first { $0.contains("the wearer added") })
        XCTAssertFalse(note.contains("photo"), note)
        XCTAssertFalse(note.contains("Mum"), "title-free, as every capture's note: \(note)")
        XCTAssertEqual(rig.h.creates.count, creates, "no response.create")
        XCTAssertEqual(rig.lastDone(), "added")
        let start = try XCTUnwrap(rig.h.records("capture_start").last)
        XCTAssertEqual(start.data["origin"]?.stringValue, "tool")
        XCTAssertEqual(start.data["source"]?.stringValue, "words")
        func outcomes() -> [RecentEntry] {
            rig.h.conversation.recentContext.log.entries.filter { $0.tool == CaptureRecent.tool(.reminder) }
        }
        await rig.h.wait { !outcomes().isEmpty }
        XCTAssertTrue(outcomes().first?.text.hasPrefix("set for ") == true, "RECENT CONVERSATION: \(outcomes().map(\.text))")
        let addedId = try XCTUnwrap(rig.cardId)
        rig.h.conversation.handle(lensAction: .undo, frameId: addedId, source: .lens)
        await rig.h.wait { rig.writer.removes.count == 1 && rig.undone.count == 1 }
        XCTAssertEqual(rig.writer.stored, [], "Undo removes it")
        await rig.h.wait { rig.h.injected.contains(CaptureMessage.removedNote(want: .reminder, source: .words)) }
        XCTAssertTrue(rig.h.injected.contains(CaptureMessage.removedNote(want: .reminder, source: .words)))
    }

    /// CAP-2: never a guessed date. A calendar event named with no day goes back to the model (refused no_day, with a
    /// response.create so it asks), and its next call with the day he gives adds it; a day that has passed is the model's to
    /// say ("That date has passed."). Neither takes a photo.
    func testWordsSourceRefusalsGoBackToTheModel() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let item = rig.speak()
        rig.respond("resp_n")
        rig.hear("Aster, add my dentist appointment", item: item)
        var creates = rig.h.creates.count
        rig.modelCalls(#"{"want":"calendar","source":"words","title":"Dentist"}"#, response: "resp_n")
        await rig.h.wait { rig.output("call_cap") != nil && rig.h.creates.count > creates }
        XCTAssertEqual(rig.output("call_cap"), CaptureMessage.wordsRefusedOutput(.noDay).encodedString())
        XCTAssertEqual(rig.h.creates.count, creates + 1, "the model asks which day")
        XCTAssertTrue(rig.writer.writes.isEmpty)
        rig.respond("resp_n2")
        let day = rig.today.adding(days: 6)
        rig.modelCalls(#"{"want":"calendar","source":"words","title":"Dentist","day":"\#(day.iso)","time":"9am"}"#,
                       response: "resp_n2", call: "call_day")
        await rig.h.wait { rig.card?.stage == .added }
        XCTAssertEqual(rig.writer.writes.first?.title, "Dentist")
        XCTAssertEqual(rig.writer.writes.first?.day, day)
        let past = rig.speak()
        rig.respond("resp_p")
        rig.hear("Aster, add the open day from last week", item: past)
        creates = rig.h.creates.count
        let gone = rig.today.adding(days: -3)
        rig.modelCalls(#"{"want":"calendar","source":"words","title":"Open day","day":"\#(gone.iso)"}"#, response: "resp_p",
                       call: "call_past")
        await rig.h.wait { rig.output("call_past") != nil && rig.h.creates.count > creates }
        XCTAssertEqual(rig.output("call_past"), CaptureMessage.wordsRefusedOutput(.passed).encodedString())
        XCTAssertEqual(rig.writer.writes.count, 1, "nothing more went in")
        XCTAssertTrue(rig.camera.takes.isEmpty)
    }

    /// The tool's refusals with a line are the model's to say (its output's line and one plain response.create), never a
    /// phone line too: Add from camera off (no claim, no capture), Seeing off (the look's own line) and a capture still
    /// reading ("Still reading the last one.", no second photo).
    func testToolRefusalsWithALineAreTheModelsToSay() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let words = "pop this flyer in my diary would you"
        rig.settings.on = false
        var item = rig.speak()
        rig.respond("resp_off")
        rig.hear(words, item: item)
        var creates = rig.h.creates.count
        rig.modelCalls(#"{"want":"calendar"}"#, response: "resp_off", call: "call_off")
        await rig.h.wait { rig.output("call_off") != nil && rig.h.creates.count > creates }
        XCTAssertEqual(rig.output("call_off"), CaptureMessage.refusedOutput(.captureOff).encodedString())
        XCTAssertEqual(rig.h.creates.count, creates + 1, "the model says it")
        XCTAssertNil(rig.h.instructions(rig.h.creates.last), "a plain create: never a phone line too")
        XCTAssertNil(rig.capture.book.owner(turn: rig.h.conversation.wearerTurnCount), "off: the turn is not claimed")
        // The model's answer to that output (the phone's create), before his next turn.
        rig.respond("resp_off_answer")
        rig.finish("resp_off_answer")
        rig.settings.on = true
        var x = rig.h.conversation.experience
        x.glassesCamera = false
        rig.h.conversation.experience = x
        item = rig.speak()
        rig.respond("resp_see")
        rig.hear(words, item: item)
        creates = rig.h.creates.count
        rig.modelCalls(#"{"want":"calendar"}"#, response: "resp_see", call: "call_see")
        await rig.h.wait { rig.output("call_see") != nil && rig.h.creates.count > creates }
        XCTAssertEqual(rig.output("call_see"), CaptureMessage.refusedOutput(.look(.cameraOff)).encodedString())
        XCTAssertEqual(rig.h.creates.count, creates + 1)
        XCTAssertNil(rig.h.instructions(rig.h.creates.last))
        XCTAssertTrue(rig.h.records("capture_start").isEmpty)
        rig.respond("resp_see_answer")
        rig.finish("resp_see_answer")
        x.glassesCamera = true
        rig.h.conversation.experience = x
        rig.reader.hold = true
        rig.nextTurn()
        rig.start()
        await rig.h.wait { rig.capture.run?.stage == .reading }
        await rig.h.settle(2.1)   // past LookGuard's 2 s gap after that still (a call within it waits the gap out, M7)
        item = rig.speak()
        rig.respond("resp_busy")
        rig.hear("and pop that flyer in my diary too", item: item)
        creates = rig.h.creates.count
        rig.modelCalls(#"{"want":"calendar"}"#, response: "resp_busy", call: "call_busy")
        await rig.h.wait { rig.output("call_busy") != nil && rig.h.creates.count > creates }
        XCTAssertEqual(rig.output("call_busy"), CaptureMessage.refusedOutput(.busy).encodedString())
        XCTAssertNil(rig.h.instructions(rig.h.creates.last))
        XCTAssertEqual(rig.camera.takes.count, 1, "no second photo")
        XCTAssertEqual(rig.capture.run?.stage, .reading, "the read goes on")
    }

    /// Only his own turn adds to his calendar (LookGuard's rule 3 and 4, as for the model's look): a capture_event call from
    /// a response the phone created (here a phone line's) is refused not_user_turn and claims nothing; one in a turn that was
    /// not addressed is refused not_addressed; both silently (no response.create, no capture). In strict mode a call that
    /// came before the words, whose words then lack the name, loses its camera stage as a look does.
    func testToolCallsThatAreNotHisAskAreRefusedSilently() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        rig.speak()   // a turn of his with no words yet (the rig's own "add this poster" is an earlier turn's)
        rig.h.conversation.sayPhoneLine("One moment.", reason: "voice_cmd:test")
        await rig.h.wait { !rig.h.creates.isEmpty }
        guard case .responseCreateBody(let body)? = rig.h.creates.last,
              let tag = body["metadata"]?[ScriptedLine.metadataKey]?.stringValue else { return XCTFail("a phone line's create") }
        rig.h.server(.responseCreated(responseId: "resp_line", metadata: [ScriptedLine.metadataKey: tag]))
        var creates = rig.h.creates.count
        rig.modelCalls(#"{"want":"calendar"}"#, response: "resp_line", call: "call_line")
        await rig.h.wait { rig.output("call_line") != nil }
        XCTAssertEqual(rig.output("call_line"), CaptureMessage.refusedOutput(.look(.notUserTurn)).encodedString())
        XCTAssertNil(rig.capture.book.owner(turn: rig.h.conversation.wearerTurnCount), "a phone response claims no turn")
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.h.creates.count, creates, "silent")
        XCTAssertTrue(rig.h.records("capture_start").isEmpty)
        let quiet = rig.speak(addressed: false)
        rig.respond("resp_na")
        rig.hear("pop this flyer in my diary would you", item: quiet)
        XCTAssertFalse(rig.h.conversation.turnAddressedByPolicy, "precondition: not addressed by the policy")
        creates = rig.h.creates.count
        rig.modelCalls(#"{"want":"calendar"}"#, response: "resp_na", call: "call_na")
        await rig.h.wait { rig.output("call_na") != nil }
        XCTAssertEqual(rig.output("call_na"), CaptureMessage.refusedOutput(.look(.notAddressed)).encodedString())
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.h.creates.count, creates, "silent")
        XCTAssertTrue(rig.h.records("capture_start").isEmpty)
        XCTAssertTrue(rig.camera.takes.isEmpty)
        let c = rig.h.conversation
        c.addressing = AddressingPolicy(strict: true)
        // LookGuard counts the latest transcript as this turn's when it landed within 0.5 s of this turn's speech end: his
        // next turn starts a moment after the last one's words.
        await rig.h.settle(0.6)
        let early = rig.speak()
        rig.h.conversation.turnAddressedByPolicy = true
        rig.respond("resp_s")
        rig.modelCalls(#"{"want":"calendar"}"#, response: "resp_s", call: "call_s")
        await rig.h.wait { rig.camera.takes.count == 1 }
        XCTAssertEqual(rig.capture.run?.origin, .tool)
        c.lookTurnVerdict(itemId: early, sideTalk: false, transcript: "pop this flyer in my diary")
        await rig.h.wait { rig.capture.run == nil && rig.camera.cancelled == 1 }
        XCTAssertEqual(rig.camera.cancelled, 1, "the camera stopped, as a look's")
        XCTAssertTrue(rig.h.records("capture_refused").contains {
            $0.data["reason"]?.stringValue == "not_addressed" && $0.data["late"]?.boolValue == true
        })
    }

    // MARK: - The c11 fix-up: his words decide the call (the skeptic's must-fix)

    /// A cold turn (no follow-up window, no Talk) whose capture_event call completed before his words: the call waits for
    /// them (at most 2 s) instead of deciding on a turn nothing has addressed yet. Named ("Aster, add this poster to my
    /// calendar"), they address it: one photo, the tool's. Unnamed, the turn was not for Aster: refused not_addressed,
    /// silently, no photo. Neither asks for a response.
    func testACallBeforeHisWordsWaitsForThem() async throws {
        for (words, photos) in [("Aster, add this poster to my calendar", 1), ("add this poster to my calendar", 0)] {
            let rig = await CaptureRig.make()
            defer { rig.cleanUp() }
            rig.camera.hold = true
            let item = rig.speak(addressed: false)
            rig.respond("resp_g")
            let creates = rig.h.creates.count
            rig.modelCalls(#"{"want":"calendar"}"#, response: "resp_g")
            await rig.h.settle(0.5)
            XCTAssertNil(rig.output("call_cap"), "\(words): the call waits for his words")
            rig.hear(words, item: item)
            await rig.h.wait { rig.output("call_cap") != nil && rig.camera.takes.count == photos }
            await rig.h.settle(0.4)
            XCTAssertEqual(rig.camera.takes.count, photos, words)
            XCTAssertEqual(rig.h.creates.count, creates, "\(words): silent")
            if photos == 1 {
                XCTAssertEqual(rig.output("call_cap"), CaptureMessage.startedOutput.encodedString())
                XCTAssertEqual(rig.h.records("capture_start").count, 1)
                XCTAssertEqual(rig.h.records("capture_start").last?.data["origin"]?.stringValue, "tool")
                XCTAssertEqual(rig.h.records("capture_intent").last?.data["why"]?.stringValue, "tool_owned",
                               "the phone path stays out of the tool's turn")
            } else {
                XCTAssertEqual(rig.output("call_cap"), CaptureMessage.refusedOutput(.look(.notAddressed)).encodedString())
                XCTAssertTrue(rig.h.records("capture_start").isEmpty)
            }
        }
    }

    /// The skeptic's probe G: a cold "Aster, add this poster to my calendar" whose words land after the call's wait. The
    /// call was decided without them (not addressed: the cold turn's policy), silently, and gave the turn back, so the
    /// phone's voice path takes his named ask as the words land: one photo, never lost to the call that came first.
    func testANamedAskWhoseWordsLandAfterTheWaitStillTakesItsPhoto() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        let item = rig.speak(addressed: false)
        rig.respond("resp_late")
        let creates = rig.h.creates.count
        rig.modelCalls(#"{"want":"calendar"}"#, response: "resp_late")
        await rig.h.wait { rig.output("call_cap") != nil }
        XCTAssertEqual(rig.output("call_cap"), CaptureMessage.refusedOutput(.look(.notAddressed)).encodedString())
        XCTAssertNil(rig.capture.book.owner(turn: rig.h.conversation.wearerTurnCount), "the turn is given back")
        let refusal = try XCTUnwrap(rig.h.records("capture_tool").last)
        XCTAssertEqual(refusal.data["words"]?.boolValue, false)
        XCTAssertEqual(refusal.data["released"]?.boolValue, true)
        rig.hear("Aster, add this poster to my calendar", item: item)
        await rig.h.wait { rig.camera.takes.count == 1 }
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.camera.takes.count, 1, "his named ask takes one photo")
        XCTAssertEqual(rig.h.records("capture_start").count, 1)
        XCTAssertEqual(rig.h.records("capture_start").last?.data["origin"]?.stringValue, "voice")
        XCTAssertEqual(rig.h.creates.count, creates, "silent")
    }

    /// B2 on his words: right after a dated answer, "Aster, add this poster to my calendar" names a thing in view. Its call
    /// came before his words, so the dated answer alone would have said no photo is needed: decided on his words once they
    /// land, it takes one photo.
    func testAfterADatedAnswerALateNamedThingInViewStillTakesItsPhoto() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.camera.hold = true
        rig.afterADatedAnswer()
        let item = rig.speak()
        rig.respond("resp_b2")
        rig.modelCalls(#"{"want":"calendar"}"#, response: "resp_b2")
        await rig.h.settle(0.4)
        XCTAssertNil(rig.output("call_cap"), "the call waits for his words")
        rig.hear("Aster, add this poster to my calendar", item: item)
        await rig.h.wait { rig.output("call_cap") != nil && rig.camera.takes.count == 1 }
        XCTAssertEqual(rig.output("call_cap"), CaptureMessage.startedOutput.encodedString(), "not no_photo_needed")
        XCTAssertEqual(rig.camera.takes.count, 1)
        XCTAssertEqual(rig.h.records("capture_start").last?.data["origin"]?.stringValue, "tool")
    }

    // MARK: - The c11 fix-up: his words add only on a turn said to Aster (the skeptic's first should-fix)

    /// The skeptic's probe A: "yeah I need to call Mum at 5 tomorrow" said to someone else (no name, no follow-up window or
    /// Talk), and the model's capture_event with source words: refused not_addressed, silently (no response.create), nothing
    /// written or shown, as the same call with source camera is. Strict mode needs the name for his words too: unnamed, it is
    /// refused (also where the policy holds the turn, as an answer after all would); named, it goes in.
    func testWordsAddOnlyOnATurnSaidToAster() async throws {
        let mum = #"{"want":"reminder","source":"words","title":"Call Mum","day":"tomorrow","time":"5pm"}"#
        let refused = CaptureMessage.refusedOutput(.look(.notAddressed)).encodedString()
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        let quiet = rig.speak(addressed: false)
        rig.respond("resp_q")
        rig.hear("yeah I need to call Mum at 5 tomorrow", item: quiet)
        XCTAssertFalse(c.turnAddressedByPolicy, "precondition: not addressed by the policy")
        let creates = rig.h.creates.count
        rig.modelCalls(mum, response: "resp_q", call: "call_q")
        await rig.h.wait { rig.output("call_q") != nil }
        XCTAssertEqual(rig.output("call_q"), refused, "side talk adds nothing")

        c.addressing = AddressingPolicy(strict: true)
        let unnamed = rig.speak()
        rig.respond("resp_s")
        rig.hear("remind me to call Mum at 5 tomorrow", item: unnamed)
        XCTAssertFalse(c.turnAddressedByPolicy, "precondition: strict mode, no name")
        rig.modelCalls(mum, response: "resp_s", call: "call_s")
        await rig.h.wait { rig.output("call_s") != nil }
        XCTAssertEqual(rig.output("call_s"), refused, "strict mode, unnamed")
        let held = rig.speak()
        c.turnAddressedByPolicy = true
        rig.respond("resp_h")
        rig.hear("remind me to call Mum at 5 tomorrow", item: held)
        rig.modelCalls(mum, response: "resp_h", call: "call_h")
        await rig.h.wait { rig.output("call_h") != nil }
        XCTAssertEqual(rig.output("call_h"), refused, "strict mode's own rule: the name")
        await rig.h.settle(0.4)
        XCTAssertEqual(rig.h.creates.count, creates, "silent, each time")
        XCTAssertTrue(rig.writer.writes.isEmpty, "nothing written")
        XCTAssertNil(rig.card, "nothing shown")
        XCTAssertTrue(rig.h.records("capture_start").isEmpty)

        let named = rig.speak()
        rig.respond("resp_n")
        rig.hear("Aster, remind me to call Mum at 5 tomorrow", item: named)
        rig.modelCalls(mum, response: "resp_n", call: "call_n")
        await rig.h.wait { rig.card?.stage == .added }
        XCTAssertEqual(rig.output("call_n"), CaptureMessage.startedWordsOutput.encodedString())
        XCTAssertEqual(rig.writer.writes.map(\.title), ["Call Mum"], "named, in strict mode: his ask")
    }

    /// A late verdict that his words were not for Aster withdraws an add from them still asking, as it withdraws a camera
    /// stage: the model's wait_for_user for the item (unnamed words in the follow-up window), after its capture_event call,
    /// takes the Add card down; nothing is written and nothing waits on the phone. Words r2 answers after all (the name as an
    /// address) keep it: that decline does not stand.
    func testALateSideTalkVerdictWithdrawsAWordsAddStillAsking() async throws {
        let ink = #"{"want":"reminder","source":"words","title":"Buy printer ink"}"#
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let item = rig.speak()
        rig.respond("resp_ink")
        rig.hear("remind me to buy printer ink", item: item)
        rig.modelCalls(ink, response: "resp_ink")
        await rig.h.wait { rig.card?.stage == .confirm }
        let cardId = try XCTUnwrap(rig.cardId)
        XCTAssertEqual(rig.capture.run?.stage, .deciding, "precondition: an undated reminder asks for his pinch")
        rig.respond("resp_wait")
        rig.decline("resp_wait")
        await rig.h.wait { rig.capture.run == nil && rig.cardId != cardId }
        XCTAssertNil(rig.capture.run, "withdrawn")
        XCTAssertNotEqual(rig.cardId, cardId, "its Add card came down")
        await rig.h.settle(0.4)
        XCTAssertTrue(rig.writer.writes.isEmpty, "nothing written")
        XCTAssertTrue(rig.inbox.items.isEmpty, "nothing waits on the phone")
        XCTAssertTrue(rig.h.records("capture_refused").contains {
            $0.data["reason"]?.stringValue == "not_addressed" && $0.data["late"]?.boolValue == true
                && $0.data["source"]?.stringValue == "words"
        })
        XCTAssertEqual(rig.lastDone(), "cancelled")

        let named = await CaptureRig.make()
        defer { named.cleanUp() }
        let call = named.speak()
        named.respond("resp_named")
        named.hear("Aster, remind me to buy printer ink", item: call)
        named.modelCalls(ink, response: "resp_named")
        await named.h.wait { named.card?.stage == .confirm }
        named.respond("resp_wait")
        named.decline("resp_wait")
        await named.h.settle(0.8)
        XCTAssertEqual(named.capture.run?.stage, .deciding, "named: r2 answers it after all, so the add still asks")
        XCTAssertEqual(named.card?.stage, .confirm)
    }

    /// His words not in when the call is decided, even after the wait (the follow-up window holds the turn): the add asks for
    /// his pinch and never goes in at once, so a late verdict can still take it back. In strict mode with the policy holding
    /// the turn, the words then land without the name: the Add card comes down, nothing written, nothing parked.
    func testAWordsAddDecidedBeforeHisWordsAsksForHisPinch() async throws {
        let mum = #"{"want":"reminder","source":"words","title":"Call Mum","day":"tomorrow","time":"5pm"}"#
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.speak()
        rig.respond("resp_u")
        rig.modelCalls(mum, response: "resp_u")
        await rig.h.wait { rig.card?.stage == .confirm || rig.card?.stage == .added }
        XCTAssertEqual(rig.card?.stage, .confirm, "it asks: his words were not in")
        XCTAssertTrue(rig.writer.writes.isEmpty, "nothing went in at once")
        XCTAssertEqual(rig.h.records("capture_tool").first { $0.data["step"]?.stringValue == "waited" }?.data["words"]?.boolValue,
                       false)

        let strict = await CaptureRig.make()
        defer { strict.cleanUp() }
        let c = strict.h.conversation
        c.addressing = AddressingPolicy(strict: true)
        let item = strict.speak()
        c.turnAddressedByPolicy = true
        strict.respond("resp_su")
        strict.modelCalls(mum, response: "resp_su")
        await strict.h.wait { strict.card?.stage == .confirm || strict.card?.stage == .added }
        let cardId = try XCTUnwrap(strict.cardId)
        XCTAssertEqual(strict.card?.stage, .confirm)
        strict.hear("remind me to call Mum at 5 tomorrow", item: item)
        await strict.h.wait { strict.capture.run == nil && strict.cardId != cardId }
        XCTAssertNil(strict.capture.run, "withdrawn: strict mode, no name")
        XCTAssertNotEqual(strict.cardId, cardId)
        await strict.h.settle(0.4)
        XCTAssertTrue(strict.writer.writes.isEmpty)
        XCTAssertTrue(strict.inbox.items.isEmpty)
    }

    // MARK: - The c11 fix-up: a second ask in one breath (the skeptic's third should-fix)

    /// The skeptic's probe B: "Aster, remind me to call Mum at 5 tomorrow and put the dentist on Friday at 9am in my
    /// calendar", two capture_event calls in one response. The phone adds one thing per ask: the first goes in (at once, with
    /// Undo); the second, another event, is told so (one_at_a_time, with a plain response.create: the model asks him to say
    /// it again), never dropped in silence. Nothing is parked.
    func testASecondAskInOneBreathIsToldNotDropped() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let item = rig.speak()
        rig.respond("resp_two")
        rig.hear("Aster, remind me to call Mum at 5 tomorrow and put the dentist on Friday at 9am in my calendar", item: item)
        let creates = rig.h.creates.count
        let mum = RealtimeFunctionCall(callId: "call_a", name: AsterTool.captureEvent.rawValue,
                                       arguments: #"{"want":"reminder","source":"words","title":"Call Mum","day":"tomorrow","time":"5pm"}"#,
                                       itemId: nil, responseId: "resp_two")
        let dentist = RealtimeFunctionCall(callId: "call_b", name: AsterTool.captureEvent.rawValue,
                                           arguments: #"{"want":"calendar","source":"words","title":"Dentist","day":"friday","time":"9am"}"#,
                                           itemId: nil, responseId: "resp_two")
        rig.h.server(.functionCallArgumentsDone(mum))
        rig.h.server(.functionCallArgumentsDone(dentist))
        rig.finish("resp_two", calls: [mum, dentist])
        await rig.h.wait { rig.output("call_b") != nil && rig.card?.stage == .added && rig.h.creates.count > creates }
        XCTAssertEqual(rig.output("call_a"), CaptureMessage.startedWordsOutput.encodedString())
        XCTAssertEqual(rig.output("call_b"), CaptureMessage.oneAtATimeOutput.encodedString(), "the second ask is told")
        XCTAssertEqual(rig.h.creates.count, creates + 1, "the model says only the first went in")
        XCTAssertNil(rig.h.instructions(rig.h.creates.last), "a plain create: the model's words, never a phone line")
        XCTAssertEqual(rig.writer.writes.map(\.title), ["Call Mum"])
        XCTAssertTrue(rig.inbox.items.isEmpty, "nothing parked")
        let told = rig.h.records("capture_tool").last { $0.data["call_id"]?.stringValue == "call_b" }
        XCTAssertEqual(told?.data["reason"]?.stringValue, "one_at_a_time")
    }

    /// The skeptic's nit (K6): a call that repeats the ask that started this turn's capture (the same words event, another
    /// case) is that ask: "already started", silently; one write, and the first is never superseded (nothing parked in To add).
    func testARepeatedCallForTheSameAskIsSilent() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let item = rig.speak()
        rig.respond("resp_rep")
        rig.hear("Aster, remind me to call Mum at 5 tomorrow", item: item)
        let creates = rig.h.creates.count
        let first = RealtimeFunctionCall(callId: "call_a", name: AsterTool.captureEvent.rawValue,
                                         arguments: #"{"want":"reminder","source":"words","title":"Call Mum","day":"tomorrow","time":"5pm"}"#,
                                         itemId: nil, responseId: "resp_rep")
        let again = RealtimeFunctionCall(callId: "call_b", name: AsterTool.captureEvent.rawValue,
                                         arguments: #"{"want":"reminder","source":"words","title":"call mum","day":"tomorrow","time":"5pm"}"#,
                                         itemId: nil, responseId: "resp_rep")
        rig.h.server(.functionCallArgumentsDone(first))
        rig.h.server(.functionCallArgumentsDone(again))
        rig.finish("resp_rep", calls: [first, again])
        await rig.h.wait { rig.output("call_b") != nil && rig.card?.stage == .added }
        await rig.h.settle(0.4)
        XCTAssertEqual(rig.output("call_b"), CaptureMessage.alreadyStartedOutput.encodedString())
        XCTAssertEqual(rig.h.creates.count, creates, "silent")
        XCTAssertEqual(rig.writer.writes.map(\.title), ["Call Mum"], "one write")
        XCTAssertTrue(rig.inbox.items.isEmpty, "the first is never superseded into To add")
    }

    /// The skeptic's nit (K7): a words call while a photo is still being read is refused "Still reading the last one." (the
    /// model says it: a plain response.create); the read goes on, nothing is parked and nothing is written.
    func testAWordsCallWhileAPhotoIsReadKeepsTheRead() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.reader.hold = true
        rig.start()
        await rig.h.wait { rig.capture.run?.stage == .reading }
        let reading = try XCTUnwrap(rig.capture.run?.id)
        let item = rig.speak()
        rig.respond("resp_busy")
        rig.hear("Aster, remind me to call Mum at 5 tomorrow", item: item)
        let creates = rig.h.creates.count
        rig.modelCalls(#"{"want":"reminder","source":"words","title":"Call Mum","day":"tomorrow","time":"5pm"}"#,
                       response: "resp_busy")
        await rig.h.wait { rig.output("call_cap") != nil && rig.h.creates.count > creates }
        XCTAssertEqual(rig.output("call_cap"), CaptureMessage.refusedOutput(.busy).encodedString())
        XCTAssertNil(rig.h.instructions(rig.h.creates.last), "the model says it, never a phone line too")
        XCTAssertEqual(rig.capture.run?.id, reading, "the read goes on")
        XCTAssertEqual(rig.capture.run?.stage, .reading)
        XCTAssertTrue(rig.inbox.items.isEmpty, "nothing parked")
        XCTAssertTrue(rig.writer.writes.isEmpty, "nothing written")
    }

    /// The skeptic's nit: with Add from camera off (as it ships), the model's words call for "Aster, remind me to call Mum at
    /// 5 tomorrow" is told what is off in his terms ("Adding reminders is off.", with the switch named in a note), never "Add
    /// from camera is off.": the model says it (a plain response.create); the turn is not claimed and nothing is written.
    func testHisWordsWithAddFromCameraOffHearWhatIsOff() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.settings.on = false
        let item = rig.speak()
        rig.respond("resp_off")
        rig.hear("Aster, remind me to call Mum at 5 tomorrow", item: item)
        let creates = rig.h.creates.count
        rig.modelCalls(#"{"want":"reminder","source":"words","title":"Call Mum","day":"tomorrow","time":"5pm"}"#,
                       response: "resp_off")
        await rig.h.wait { rig.output("call_cap") != nil && rig.h.creates.count > creates }
        XCTAssertEqual(rig.output("call_cap"), CaptureMessage.wordsOffOutput(want: .reminder).encodedString())
        XCTAssertNil(rig.h.instructions(rig.h.creates.last), "a plain create: the model says it")
        XCTAssertNil(rig.capture.book.owner(turn: rig.h.conversation.wearerTurnCount), "off: the turn is not claimed")
        XCTAssertTrue(rig.writer.writes.isEmpty)
    }

    // MARK: - C11: the capture route's client (C13's POST /api/device/capture/read)

    /// With capture_event not pinned (today's server) nothing changes: the photo is read on the live import route only, and
    /// the context block keeps the phone's capability line. After the server update the session pins capture_event: the
    /// same photo goes to the capture route instead (through the real AsterAPI client against a stub server: its route, the
    /// device header, the body's exact allowlist and its 14 s), its answer is read by CaptureResponseParser, the import route
    /// is never called, and the phone's capability line goes (the server's own capture line takes over).
    func testPinnedSessionReadsOnTheCaptureRoute() async throws {
        let stub = CaptureStubServer.shared
        let old = await CaptureRig.make()
        defer { old.cleanUp() }
        var x = old.h.conversation.experience
        x.personalUse = true
        x.cameraPersonalOverride = true
        old.h.conversation.experience = x
        old.useStubAPI()
        stub.reset([AsterAPI.memoryImportRoute: (200, old.poster().encodedString()),
                    AsterAPI.captureReadRoute: (200, old.captureAnswer())])
        old.start()
        await old.h.wait { old.card?.stage == .added }
        XCTAssertEqual(stub.paths, [AsterAPI.memoryImportRoute], "today's server: the import route only")
        XCTAssertEqual(old.h.conversation.buildContext().capabilityLines.count, 1, "the phone's line stays")

        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        rig.h.conversation.experience = x
        rig.useStubAPI()
        rig.pinCaptureEvent()
        stub.reset([AsterAPI.captureReadRoute: (200, rig.captureAnswer(title: "Riverside Book Fair", inDays: 12)),
                    AsterAPI.memoryImportRoute: (500, #"{"error":{"code":"internal_error","message":"no"}}"#)])
        rig.start()
        await rig.h.wait { rig.card?.stage == .added }
        XCTAssertEqual(stub.paths, [AsterAPI.captureReadRoute], "the capture route, and only it")
        let seen = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(seen.method, "POST")
        XCTAssertEqual(seen.header("X-Aster-Device"), "test-token")
        XCTAssertEqual(seen.bodyKeys, ["job", "timezone", "at", "want", "image"], "the route's exact allowlist")
        XCTAssertEqual(seen.body?["want"] as? String, "calendar")
        XCTAssertEqual((seen.body?["image"] as? [String: Any])?["mime"] as? String, "image/jpeg")
        XCTAssertEqual(seen.timeout, 14)
        XCTAssertEqual(rig.writer.writes.first?.title, "Riverside Book Fair")
        XCTAssertEqual(rig.writer.writes.first?.day, rig.today.adding(days: 12))
        let read = try XCTUnwrap(rig.h.records("capture_read").last)
        XCTAssertEqual(read.data["route"]?.stringValue, "capture")
        XCTAssertEqual(read.data["status"]?.stringValue, "ok")
        XCTAssertEqual(rig.h.conversation.buildContext().capabilityLines, [], "the server's own line takes over")
    }

    /// A server whose session pins capture_event but answers the capture route 403 device_scope (today's guard) or 404 has no
    /// capture route: the same photo is read on the live import route at once (one try on each), and that is remembered for
    /// 30 min (the next capture goes straight to the import route). A busy 503 falls back once too, and is not remembered.
    /// The device is kept: none of these is a repair code.
    func testCaptureRouteFallsBackToImportOn403And404() async throws {
        let stub = CaptureStubServer.shared
        for (status, code, remembered) in [(403, "device_scope", true), (404, "not_found", true), (503, "capture_busy", false)] {
            let rig = await CaptureRig.make()
            defer { rig.cleanUp() }
            rig.useStubAPI()
            rig.pinCaptureEvent()
            stub.reset([AsterAPI.captureReadRoute: (status, #"{"error":{"code":"\#(code)","message":"no"}}"#),
                        AsterAPI.memoryImportRoute: (200, rig.poster().encodedString())])
            rig.start()
            await rig.h.wait { rig.card?.stage == .added }
            XCTAssertEqual(stub.paths, [AsterAPI.captureReadRoute, AsterAPI.memoryImportRoute], "\(status): one try on each")
            XCTAssertEqual(stub.requests.last?.body?["origin"] as? String, "glasses", "the import route's own body")
            XCTAssertEqual(rig.writer.writes.count, 1, "\(status)")
            let reads = rig.h.records("capture_read")
            XCTAssertTrue(reads.contains { $0.data["route"]?.stringValue == "capture" && $0.data["http"]?.intValue == status },
                          "\(status): \(reads.map(\.data))")
            XCTAssertTrue(reads.contains { $0.data["route"]?.stringValue == "import" && $0.data["status"]?.stringValue == "ok" })
            XCTAssertEqual(rig.capture.routeMissingUntil != nil, remembered, "\(status)")
            XCTAssertTrue(rig.h.records("device_cleared").isEmpty, "\(status): the device is kept")
            // The skeptic's nit: this rig's token store never holds the test token, so the log check alone cannot fail; the
            // rule that keeps the device is the client's own (none of these is a repair code).
            XCTAssertFalse(AsterAPIError(status: status, code: code, message: "no").requiresRepair, "\(status) \(code)")
            rig.nextTurn()
            rig.start()
            await rig.h.wait(seconds: 12) { rig.writer.writes.count == 2 }
            XCTAssertEqual(rig.writer.writes.count, 2, "\(status)")
            let captureTries = stub.paths.filter { $0 == AsterAPI.captureReadRoute }.count
            XCTAssertEqual(captureTries, remembered ? 1 : 2, "\(status): \(stub.paths)")
        }
    }
}

// MARK: - The phone (C9): Home's "To add" list and the notice

/// How many times the one notice was taken back.
@MainActor
private final class Withdrawals {
    var count = 0
}

/// Home's "To add" list (the real CaptureInboxHome) in a window at an iPhone's width, as Home draws it: shown, so its
/// clock runs. The same host the whole time, so a stale drawing stays stale.
@MainActor
private final class ToAddOnScreen {
    private let host: UIHostingController<CaptureInboxHome>
    private let window: UIWindow

    init(_ view: CaptureInboxHome) {
        host = UIHostingController(rootView: view)
        // The window's safe area (the top and bottom insets) is not the list's: without it, nothing drawn measures 0.
        host.safeAreaRegions = []
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: .zero)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.isHidden = false
        host.view.layoutIfNeeded()
    }

    /// The height it draws now: 0 when it draws nothing.
    var height: CGFloat {
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        return host.sizeThatFits(in: CGSize(width: 393, height: 10_000)).height
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }
}

/// Wave 2 capture C9 (design §2.8; critique M11, M12; the build plan's C9): adds, Dismisses and Undos from the phone, and the
/// notice's open, on the real controller and lens with the fakes above. His tap is the decision; every add goes through
/// the writer (the recording fake: nothing reaches Calendar or Reminders) and has an Undo; nothing is spoken.
@MainActor
final class CapturePhoneHostTests: XCTestCase {
    /// C7's services over the rig's inbox and writer, as wireCapture makes them (a tap on the phone takes no photo and reads
    /// nothing); `withdrawn` counts the notice's withdrawals.
    private func services(_ rig: CaptureRig, withdrawn: Withdrawals = Withdrawals()) -> CaptureServices {
        CaptureServices(inbox: rig.inbox, writer: rig.writer, takeStill: { throw LookCaptureError(.internalError) },
                        read: { _, _, _, _ in .null }, readCapture: { _, _, _, _, _ in .null },
                        saveNote: { _, _ in .refused(.memoryOff) }, undoNote: { _ in false },
                        postNotice: { _ in }, withdrawNotice: { withdrawn.count += 1 })
    }

    /// A capture whose Add (or pick) card ran out: it waits on the phone. Its run id and that card's id.
    @discardableResult
    private func park(_ rig: CaptureRig, _ answer: JSONValue? = nil) async throws -> (runId: String, cardId: String) {
        rig.reader.answer = answer ?? rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm || rig.card?.stage == .choose }
        let runId = try XCTUnwrap(rig.capture.run?.id)
        let cardId = try XCTUnwrap(rig.cardId)
        rig.h.lens.clearCard(id: cardId, reason: "ttl")
        await rig.h.wait { rig.inbox.items.contains { $0.id == runId } }
        XCTAssertTrue(rig.writer.writes.isEmpty, "precondition: nothing went in")
        return (runId, cardId)
    }

    private func parked(_ rig: CaptureRig, _ answer: JSONValue? = nil) async throws -> String {
        try await park(rig, answer).runId
    }

    /// Add on Home's list writes through the writer, takes the item off the list and opens its Undo (the vault note too;
    /// the Added card on the lens, because its conversation is still live). Undo from the phone removes the event and the
    /// note (the Added card still up becomes the Removed card); a second Undo finds nothing.
    func testPhoneAddWritesThroughTheWriterWithUndo() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        let runId = try await parked(rig)
        let outcome = await c.captureAddFromPhone(id: runId)
        guard case .added(let undoId, let summary) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(undoId, runId)
        XCTAssertTrue(summary.hasPrefix("Added to calendar \u{00B7} "), summary)
        XCTAssertTrue(summary.hasSuffix("Northbridge Hackathon"), summary)
        XCTAssertEqual(rig.writer.writes.map(\.title), ["Northbridge Hackathon"])
        XCTAssertEqual(rig.writer.stored, ["ek-1"])
        XCTAssertTrue(rig.writer.requests.isEmpty, "full access: nothing asked")
        XCTAssertTrue(rig.inbox.items.isEmpty, "it left the list")
        XCTAssertEqual(rig.capture.lastAdded?.refs.map(\.identifier), ["ek-1"], "its Undo")
        XCTAssertEqual(rig.notes.count, 1, "the vault note")
        await rig.h.wait { rig.card?.stage == .added }
        XCTAssertEqual(rig.card?.stage, .added, "its conversation is live: the Added card")
        XCTAssertTrue(rig.h.records("capture_pinch").contains {
            $0.data["source"]?.stringValue == "phone" && $0.data["action"]?.stringValue == "add"
        })
        XCTAssertTrue(rig.h.records("capture_done").contains {
            $0.data["id"]?.stringValue == runId && $0.data["outcome"]?.stringValue == "added" && $0.data["why"]?.stringValue == "phone"
        })

        let undo = await c.captureUndoFromPhone(runId: runId)
        XCTAssertEqual(undo, .removed)
        XCTAssertEqual(rig.writer.removes.map(\.identifier), ["ek-1"])
        XCTAssertTrue(rig.writer.stored.isEmpty)
        XCTAssertEqual(rig.undone, rig.noteIds, "and its vault note")
        XCTAssertNil(rig.capture.lastAdded)
        await rig.h.wait { rig.card?.stage == .removed }
        XCTAssertEqual(rig.card?.stage, .removed, "the Added card still up says Removed")
        XCTAssertTrue(rig.h.injected.contains(CaptureMessage.removedNote(want: .calendar)), "its conversation hears it")
        let again = await c.captureUndoFromPhone(runId: runId)
        XCTAssertEqual(again, .stale, "one Undo")
        XCTAssertEqual(rig.writer.removes.count, 1)
        XCTAssertTrue(rig.h.creates.isEmpty, "nothing spoken: \(rig.lines)")
    }

    /// Access never asked: the tap is where iOS asks (the writer asks only with Aster in front). He says no: nothing is
    /// written and the item waits; the next tap asks nothing more (iOS asks once). Allowed later, the tap adds it.
    func testPhoneAddAsksOnlyOnTheTapAndKeepsTheItemWhenOff() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        let runId = try await parked(rig)
        rig.writer.accessNow[.calendar] = .undetermined
        rig.writer.grantOnRequest = .denied
        let refused = await c.captureAddFromPhone(id: runId)
        XCTAssertEqual(refused, .accessOff(.calendar))
        XCTAssertEqual(rig.writer.requests, [.calendar], "asked on his tap")
        XCTAssertTrue(rig.writer.writes.isEmpty)
        XCTAssertEqual(rig.inbox.items.map(\.id), [runId], "it waits")
        let again = await c.captureAddFromPhone(id: runId)
        XCTAssertEqual(again, .accessOff(.calendar))
        XCTAssertEqual(rig.writer.requests, [.calendar], "never asked again after a No")
        XCTAssertNil(rig.capture.lastAdded)
        // He turned it on in iPhone Settings.
        rig.writer.accessNow[.calendar] = .full
        let added = await c.captureAddFromPhone(id: runId)
        guard case .added = added else { return XCTFail("\(added)") }
        XCTAssertEqual(rig.writer.writes.count, 1)
        XCTAssertTrue(rig.inbox.items.isEmpty)
    }

    /// An item of several events: Add on one adds that one and the others keep waiting (never lost); adding the other too
    /// empties the item. An event that is not there adds nothing.
    func testPhoneAddOfOneOfSeveralKeepsTheOthers() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        let runId = try await parked(rig, rig.twoEvents())
        XCTAssertEqual(rig.inbox.items.first?.events.map(\.title), ["Northbridge Hackathon", "Riverside Book Fair"])
        let none = await c.captureAddFromPhone(id: runId, eventIndex: 5)
        XCTAssertEqual(none, .gone)
        let first = await c.captureAddFromPhone(id: runId, eventIndex: 1)
        guard case .added = first else { return XCTFail("\(first)") }
        XCTAssertEqual(rig.writer.writes.map(\.title), ["Riverside Book Fair"])
        XCTAssertEqual(rig.inbox.items.first?.events.map(\.title), ["Northbridge Hackathon"], "the other waits")
        XCTAssertEqual(rig.inbox.items.first?.reason, .expired)
        let second = await c.captureAddFromPhone(id: runId, eventIndex: 0)
        guard case .added = second else { return XCTFail("\(second)") }
        XCTAssertEqual(rig.writer.writes.map(\.title), ["Riverside Book Fair", "Northbridge Hackathon"])
        XCTAssertTrue(rig.inbox.items.isEmpty)
        XCTAssertEqual(rig.capture.lastAdded?.refs.count, 2, "one capture, one Undo")
    }

    /// The lens offers the parked item again while he taps Add on the phone: the phone's tap decides, the lens card goes
    /// (unparked), and a late pinch on that card writes nothing: never twice.
    func testPhoneAddTakesOverTheLensReofferSoNothingIsWrittenTwice() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        let (runId, first) = try await park(rig)
        rig.h.lens.debugForceLostForTests()
        await rig.h.settle(0.2)
        rig.h.lens.debugForceAvailableForTests()
        await rig.h.wait { rig.card?.stage == .confirm && rig.cardId != first }
        let reoffer = try XCTUnwrap(rig.cardId)
        XCTAssertEqual(rig.capture.run?.id, runId, "precondition: the lens offers it again")
        let outcome = await c.captureAddFromPhone(id: runId)
        guard case .added = outcome else { return XCTFail("\(outcome)") }
        XCTAssertNotEqual(rig.cardId, reoffer, "the re-offer card went")
        XCTAssertNil(rig.capture.run, "the lens's run for it ended: decided on the phone")
        XCTAssertTrue(rig.h.records("capture_phone").contains {
            $0.data["op"]?.stringValue == "took_over" && $0.data["id"]?.stringValue == runId
        })
        c.handle(lensAction: .add, frameId: reoffer, source: .lens)
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.writer.writes.count, 1, "never written twice")
        XCTAssertTrue(rig.inbox.items.isEmpty, "decided on the phone: never parked again")
    }

    /// Dismiss on the phone: the item goes and nothing is written; a write approved while the phone was locked is
    /// cancelled the same way (the unlock writes only what still waits).
    func testDismissFromPhoneWritesNothing() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        let runId = try await parked(rig)
        XCTAssertTrue(c.captureDismissFromPhone(id: runId))
        XCTAssertTrue(rig.inbox.items.isEmpty)
        XCTAssertFalse(c.captureDismissFromPhone(id: runId), "not there any more")
        XCTAssertTrue(rig.h.records("capture_done").contains {
            $0.data["id"]?.stringValue == runId && $0.data["outcome"]?.stringValue == "cancelled"
        })
        XCTAssertTrue(rig.h.injected.contains(CaptureMessage.cancelledNote(want: .calendar)))

        rig.nextTurn()
        rig.writer.locked = true
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.card?.stage == .deferred }
        let locked = try XCTUnwrap(rig.inbox.items.first { $0.reason == .locked }?.id)
        let lockedAdd = await c.captureAddFromPhone(id: locked)
        XCTAssertEqual(lockedAdd, .gone, "it adds itself at the unlock: no Add for it")
        XCTAssertTrue(c.captureDismissFromPhone(id: locked))
        rig.writer.locked = false
        c.captureUnlocked()
        await rig.h.settle(0.3)
        XCTAssertTrue(rig.writer.stored.isEmpty, "the dismissed write never goes in")
        XCTAssertEqual(rig.writer.writes.count, 1, "only the locked try before the Dismiss")
    }

    /// The notice ("Finish adding"): opened with Aster in front, iOS is asked once and the waiting item goes in with its
    /// Undo; the Added card goes up, its conversation being live. With nothing waiting for access, an open asks nothing.
    /// An item of several waits on the list for his pick (asked once, nothing written).
    func testNoticeOpenAsksOnceAndAddsTheWaitingItem() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        rig.writer.accessNow[.calendar] = .undetermined
        rig.writer.grantOnRequest = nil
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { !rig.inbox.items.isEmpty && rig.problem != nil }
        XCTAssertEqual(rig.notices, [.calendar], "precondition: the notice went")
        XCTAssertEqual(rig.writer.requests, [.calendar], "precondition: the run could not ask")
        rig.writer.grantOnRequest = .full
        let outcome = await c.captureNoticeOpened()
        guard case .added = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(rig.writer.requests, [.calendar, .calendar], "one ask for the notice")
        XCTAssertEqual(rig.writer.writes.count, 1)
        XCTAssertTrue(rig.inbox.items.isEmpty)
        XCTAssertNotNil(rig.capture.lastAdded, "with Undo")
        await rig.h.wait { rig.card?.stage == .added }
        XCTAssertEqual(rig.card?.stage, .added)
        let nothing = await c.captureNoticeOpened()
        XCTAssertEqual(nothing, .gone)
        XCTAssertEqual(rig.writer.requests.count, 2, "nothing waits for access: nothing asked")

        // A pick card's capture waiting for access: his pick on the list.
        rig.nextTurn()
        rig.writer.accessNow[.calendar] = .undetermined
        rig.writer.grantOnRequest = nil
        rig.reader.answer = rig.twoEvents()
        rig.start()
        await rig.h.wait { rig.card?.stage == .choose }
        c.handle(lensAction: .choiceA, frameId: try XCTUnwrap(rig.cardId), source: .lens)
        await rig.h.wait { rig.inbox.items.contains { $0.reason == .permission } }
        rig.writer.grantOnRequest = .full
        let pick = await c.captureNoticeOpened()
        XCTAssertEqual(pick, .choose)
        XCTAssertEqual(rig.writer.requests.count, 4, "asked once for this notice")
        XCTAssertEqual(rig.writer.writes.count, 1, "nothing written without his pick")
        XCTAssertEqual(rig.inbox.items.first?.events.count, 2)
    }

    // MARK: Add from camera off (the c9 fix-up)

    /// The c9 skeptic's must-fix: with Add from camera switched off after a capture was parked, nothing of capture shows,
    /// asks or writes on the phone. Home draws no To add list; Add and the notice's open ask nothing and write nothing,
    /// though iOS would say yes; Dismiss does nothing. The item waits out its 24 h, hidden; switched back on, Home shows it
    /// again and the notice's open asks once and adds it.
    func testWithAddFromCameraOffNothingOnThePhoneShowsAsksOrWrites() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        let s = services(rig)
        rig.writer.accessNow[.calendar] = .undetermined
        rig.writer.grantOnRequest = nil
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.inbox.items.contains { $0.reason == .permission } && rig.problem != nil }
        let id = try XCTUnwrap(rig.inbox.items.first?.id, "precondition: it waits for the access")
        let asks = rig.writer.requests.count
        let creates = rig.h.creates.count
        rig.writer.grantOnRequest = .full   // asked now, iOS would say yes
        func home() -> CaptureInboxHome {
            CaptureInboxHome(services: s, captureOn: c.captureSettings.on, access: { rig.writer.access($0) },
                             actions: CaptureInboxActions())
        }
        let shown = ToAddOnScreen(home())
        XCTAssertGreaterThan(shown.height, 0, "precondition: Home lists it while Add from camera is on")
        shown.close()
        // He switches Add from camera off.
        rig.settings.on = false
        XCTAssertFalse(c.captureSettings.on)
        let off = ToAddOnScreen(home())
        XCTAssertEqual(off.height, 0, accuracy: 0.5, "Home draws nothing of capture")
        off.close()
        let add = await c.captureAddFromPhone(id: id)
        XCTAssertEqual(add, .gone, "Add does nothing")
        let notice = await c.captureNoticeOpened()
        XCTAssertEqual(notice, .gone, "the notice's open does nothing")
        XCTAssertFalse(c.captureDismissFromPhone(id: id), "Dismiss does nothing")
        XCTAssertEqual(rig.writer.requests.count, asks, "nothing asked")
        XCTAssertTrue(rig.writer.writes.isEmpty, "nothing written")
        XCTAssertNil(rig.capture.lastAdded)
        XCTAssertEqual(rig.inbox.items.map(\.id), [id], "it waits out its 24 h, hidden")
        XCTAssertEqual(rig.h.creates.count, creates, "nothing said: \(rig.lines)")
        // Switched back on.
        rig.settings.on = true
        let again = ToAddOnScreen(home())
        XCTAssertGreaterThan(again.height, 0, "Home lists it again")
        again.close()
        let added = await c.captureNoticeOpened()
        guard case .added = added else { return XCTFail("\(added)") }
        XCTAssertEqual(rig.writer.requests.count, asks + 1, "asked once")
        XCTAssertEqual(rig.writer.writes.count, 1)
        XCTAssertTrue(rig.inbox.items.isEmpty)
    }

    /// The c9 skeptic's must-fix: Add from camera going off takes the one notice back and stops a notice's open still
    /// waiting for Aster in front (AppModel's settings watch calls this; CaptureScreensWiringTests pins that).
    func testSwitchingAddFromCameraOffTakesTheNoticeBackAndStopsAWaitingOpen() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let withdrawn = Withdrawals()
        let s = services(rig, withdrawn: withdrawn)
        let waiting = Task<Void, Never> { @MainActor in try? await Task.sleep(nanoseconds: 30_000_000_000) }
        s.noticeTask = waiting
        s.switchedOff()
        XCTAssertEqual(withdrawn.count, 1, "the notice goes")
        XCTAssertNil(s.noticeTask)
        XCTAssertTrue(waiting.isCancelled, "the open waiting for Aster in front stops")
        waiting.cancel()
    }

    // MARK: The list's clock (the c9 fix-up)

    /// The c9 skeptic's should-fix: the list ends an add's 60 s Undo and a line's 8 s on time by its own clock, with nothing
    /// else changing (Home's 1 s tick never redrew it, so a dead Undo stayed on Home). One drawing the whole time.
    func testToAddEndsItsUndoAndItsLineOnTime() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let s = services(rig)
        var undo = CapturePhoneState()
        XCTAssertTrue(undo.beginAdd("e_run_clock"))
        undo.finishAdd(.added(runId: "e_run_clock", summary: "Added to calendar \u{00B7} Fri 6 Nov \u{00B7} Northbridge Hackathon"),
                       at: Date().addingTimeInterval(1.5 - CapturePhoneState.undoSeconds))
        s.phone = undo
        let screen = ToAddOnScreen(CaptureInboxHome(services: s, captureOn: true, access: { _ in .full },
                                                    actions: CaptureInboxActions()))
        defer { screen.close() }
        XCTAssertGreaterThan(screen.height, 0, "precondition: the Undo shows, 1.5 s before its 60 s are over")
        try await Task.sleep(nanoseconds: 3_000_000_000)
        XCTAssertEqual(screen.height, 0, accuracy: 0.5, "its 60 s are over: gone from Home, with nothing else changing")
        var failed = CapturePhoneState()
        XCTAssertTrue(failed.beginAdd("e_run_clock"))
        failed.finishAdd(.failed, at: Date().addingTimeInterval(1.5 - CapturePhoneState.messageSeconds))
        s.phone = failed
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertGreaterThan(screen.height, 0, "precondition: the line shows, 1.5 s before its 8 s are over")
        try await Task.sleep(nanoseconds: 3_000_000_000)
        XCTAssertEqual(screen.height, 0, accuracy: 0.5, "its 8 s are over")
    }

    // MARK: An item's 24 h (the c9 fix-up)

    /// The c9 skeptic's should-fix: Aster kept running past an item's 24 h and nothing swept the inbox since. Home's list
    /// has no row for it; Add reads the inbox again first, so it finds nothing to write, asks nothing and writes nothing; and
    /// the notice's open finds nothing waiting for the access.
    func testAnItemPastItsDayIsNeitherListedNorAddedFromThePhone() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        let runId = try await parked(rig)
        rig.inboxClock.ahead = 25 * 3600
        XCTAssertEqual(rig.inbox.items.map(\.id), [runId], "precondition: not swept yet")
        let later = CaptureCard.Context(now: Date().addingTimeInterval(25 * 3600), zone: CaptureRig.zone, uses24h: true)
        XCTAssertNil(CaptureInboxCopy.block(items: rig.inbox.items, state: CapturePhoneState(), access: { rig.writer.access($0) },
                                            context: later), "no row past its 24 h")
        let outcome = await c.captureAddFromPhone(id: runId)
        XCTAssertEqual(outcome, .gone)
        XCTAssertTrue(rig.writer.writes.isEmpty, "never written past its 24 h")
        XCTAssertTrue(rig.writer.requests.isEmpty, "nothing asked")
        XCTAssertTrue(rig.inbox.items.isEmpty, "the add read the inbox again: it is gone")

        // One waiting for the access, past its 24 h: the notice's open asks nothing.
        rig.inboxClock.ahead = 0
        rig.nextTurn()
        rig.writer.accessNow[.calendar] = .undetermined
        rig.writer.grantOnRequest = nil
        rig.reader.answer = rig.poster()
        rig.start()
        await rig.h.wait { rig.inbox.items.contains { $0.reason == .permission } }
        let asks = rig.writer.requests.count
        rig.inboxClock.ahead = 25 * 3600
        rig.writer.grantOnRequest = .full
        let notice = await c.captureNoticeOpened()
        XCTAssertEqual(notice, .gone)
        XCTAssertEqual(rig.writer.requests.count, asks, "nothing asked for an item past its 24 h")
        XCTAssertTrue(rig.writer.writes.isEmpty)
        XCTAssertTrue(rig.inbox.items.isEmpty)
    }

    // MARK: Rules no test held (the c9 fix-up)

    /// The c9 skeptic's should-fix (its mutations MA and MB): an item parked in an earlier conversation, added and then
    /// undone from the phone while a new conversation is live. The add goes in with its Undo and the Undo removes it, but
    /// the new conversation gets nothing of either: no Added or Removed card on the lens, no note to its model, no History
    /// card and no line.
    func testAPhoneAddAndUndoOfAnEarlierConversationsItemReachNothingOfTheNewOne() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        let runId = try await parked(rig)
        // A new conversation (beginConversationIfNeeded bumps the epoch): live, with the lens up.
        rig.capture.conversationEpoch += 1
        await rig.h.settle(0.2)
        let injected = rig.h.injected.count
        let creates = rig.h.creates.count
        let cards = rig.history.current?.cards.count ?? 0
        let outcome = await c.captureAddFromPhone(id: runId)
        guard case .added = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(rig.writer.writes.count, 1, "it went in")
        XCTAssertEqual(rig.capture.lastAdded?.runId, runId, "with its Undo")
        await rig.h.settle(0.3)
        XCTAssertNil(rig.card, "no Added card in a conversation it was not parked in")
        let undo = await c.captureUndoFromPhone(runId: runId)
        XCTAssertEqual(undo, .removed)
        XCTAssertEqual(rig.writer.removes.count, 1, "the Undo removed it")
        await rig.h.settle(0.3)
        XCTAssertNil(rig.card, "no Removed card either")
        XCTAssertEqual(rig.h.injected.count, injected, "the new conversation's model hears nothing: \(rig.h.injected.suffix(2))")
        XCTAssertEqual(rig.history.current?.cards.count ?? 0, cards, "no History card")
        XCTAssertEqual(rig.h.creates.count, creates, "nothing said: \(rig.lines)")
    }

    /// The c9 skeptic's should-fix (its mutation MC): while a phone add waits on the iOS prompt, the lens coming back offers
    /// nothing, though the item is still the newest parked one. No capture card, a pinch on whatever the lens shows writes
    /// nothing, and it goes in once.
    func testTheLensOffersNothingWhileAPhoneAddWaitsOnItsAsk() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        let runId = try await parked(rig)
        rig.writer.accessNow[.calendar] = .undetermined
        rig.writer.grantOnRequest = .full
        rig.writer.holdRequests = true
        let add = Task { @MainActor in await c.captureAddFromPhone(id: runId) }
        await rig.h.wait { rig.writer.requests.count == 1 }
        XCTAssertEqual(rig.writer.requests.count, 1, "precondition: iOS is asking")
        rig.h.lens.debugForceLostForTests()
        await rig.h.settle(0.2)
        rig.h.lens.debugForceAvailableForTests()
        await rig.h.settle(0.6)
        XCTAssertNil(rig.capture.run, "the lens offers nothing while the phone adds it")
        XCTAssertNil(rig.card, "no capture card")
        if rig.card != nil, let frame = rig.cardId { c.handle(lensAction: .add, frameId: frame, source: .lens) }
        rig.writer.holdRequests = false
        let outcome = await add.value
        guard case .added = outcome else { return XCTFail("\(outcome)") }
        await rig.h.settle(0.3)
        XCTAssertEqual(rig.writer.writes.count, 1, "written once")
        XCTAssertTrue(rig.inbox.items.isEmpty, "decided on the phone: never parked again")
    }

    /// The c9 skeptic's should-fix (its mutation MD): Dismiss on the phone while the lens offers the same item again takes
    /// that card off the lens and ends its run, so a late pinch on it writes nothing.
    func testDismissWhileTheLensOffersItAgainTakesThatCardOff() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        let (runId, first) = try await park(rig)
        rig.h.lens.debugForceLostForTests()
        await rig.h.settle(0.2)
        rig.h.lens.debugForceAvailableForTests()
        await rig.h.wait { rig.card?.stage == .confirm && rig.cardId != first }
        let reoffer = try XCTUnwrap(rig.cardId)
        XCTAssertEqual(rig.capture.run?.id, runId, "precondition: the lens offers it again")
        XCTAssertTrue(c.captureDismissFromPhone(id: runId))
        await rig.h.settle(0.2)
        XCTAssertNotEqual(rig.cardId, reoffer, "its card went")
        XCTAssertNil(rig.capture.run, "the lens's run for it ended")
        c.handle(lensAction: .add, frameId: reoffer, source: .lens)
        await rig.h.settle(0.3)
        XCTAssertTrue(rig.writer.writes.isEmpty, "a late pinch writes nothing")
        XCTAssertTrue(rig.inbox.items.isEmpty, "dismissed: never parked again")
    }

    // MARK: Home's Undo is the open one's (the c9 fix-up)

    /// The c9 skeptic's nit: Home's "Added to calendar · … Undo" shows only while that add is still the open Undo. The
    /// lens's Undo on its Added card takes it, and so does a newer add; Home's Undo then goes too, by the list's clock (a
    /// tap on it would have removed nothing, and said nothing).
    func testHomesUndoShowsOnlyWhileItsAddIsStillTheOpenUndo() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        let s = services(rig)
        let screen = ToAddOnScreen(CaptureInboxHome(services: s, captureOn: true, access: { _ in .full },
                                                    undoOpen: { c.captureUndoOpen(runId: $0) }, actions: CaptureInboxActions()))
        defer { screen.close() }
        func shown(_ outcome: CapturePhoneOutcome, for id: String) {
            var state = CapturePhoneState()
            XCTAssertTrue(state.beginAdd(id))
            state.finishAdd(outcome, at: Date())
            s.phone = state
        }
        // The lens's Undo.
        let first = try await parked(rig)
        let added = await c.captureAddFromPhone(id: first)
        guard case .added = added else { return XCTFail("\(added)") }
        shown(added, for: first)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(c.captureUndoOpen(runId: first))
        XCTAssertGreaterThan(screen.height, 0, "precondition: Home's Undo shows")
        await rig.h.wait { rig.card?.stage == .added }
        c.handle(lensAction: .undo, frameId: try XCTUnwrap(rig.cardId), source: .lens)
        await rig.h.wait { rig.writer.removes.count == 1 }
        XCTAssertFalse(c.captureUndoOpen(runId: first), "precondition: the lens's Undo took it")
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(screen.height, 0, accuracy: 0.5, "Home's Undo went with it")

        // A newer add.
        rig.nextTurn()
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.start()
        await rig.h.wait { rig.card?.stage == .confirm }
        let second = try XCTUnwrap(rig.capture.run?.id)
        rig.h.lens.clearCard(id: try XCTUnwrap(rig.cardId), reason: "ttl")
        await rig.h.wait { rig.inbox.items.contains { $0.id == second } }
        let again = await c.captureAddFromPhone(id: second)
        guard case .added = again else { return XCTFail("\(again)") }
        shown(again, for: second)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertGreaterThan(screen.height, 0, "precondition: Home's Undo shows")
        rig.nextTurn()
        rig.reader.answer = rig.poster(title: "Riverside Book Fair")
        rig.start()
        await rig.h.wait { rig.capture.lastAdded != nil && rig.capture.lastAdded?.runId != second }
        XCTAssertFalse(c.captureUndoOpen(runId: second), "precondition: the newer add took the open Undo")
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(screen.height, 0, accuracy: 0.5, "Home's Undo went")
    }

    // MARK: The notice goes once nothing waits for it (the c9 fix-up)

    /// The c9 skeptic's nit: the one notice ("Finish adding") goes once nothing waits for an access it asks for, whichever
    /// way that happens: Settings' Allow gave the access (captureAllow asks for this check), the item's 24 h ran out, the
    /// item left the inbox another way (here taken out, as an add on the lens or at the unlock does), or Forget everything.
    /// While an item still waits for an access that is not there, the notice stays.
    func testTheNoticeGoesOnceNothingWaitsForItsAccess() async throws {
        let rig = await CaptureRig.make()
        defer { rig.cleanUp() }
        let withdrawn = Withdrawals()
        let s = services(rig, withdrawn: withdrawn)
        rig.writer.grantOnRequest = nil
        func waitForAccess() async throws -> String {
            rig.nextTurn()
            rig.writer.accessNow[.calendar] = .undetermined
            rig.reader.answer = rig.poster()
            let before = rig.notices.count
            rig.start()
            await rig.h.wait { rig.notices.count > before && rig.inbox.items.contains { $0.reason == .permission } }
            return try XCTUnwrap(rig.inbox.items.first { $0.reason == .permission }?.id)
        }
        _ = try await waitForAccess()
        XCTAssertEqual(withdrawn.count, 0, "it waits for an access that is not there: the notice stays")
        // Settings' Allow.
        rig.writer.accessNow[.calendar] = .full
        s.withdrawNoticeIfDone()
        XCTAssertEqual(withdrawn.count, 1, "the access is there now")
        // Its 24 h run out (the next read sweeps it).
        rig.writer.accessNow[.calendar] = .undetermined
        rig.inboxClock.ahead = 25 * 3600
        rig.inbox.refresh()
        XCTAssertTrue(rig.inbox.items.isEmpty)
        XCTAssertEqual(withdrawn.count, 2, "nothing waits any more")
        rig.inboxClock.ahead = 0
        // It leaves the inbox another way.
        let taken = try await waitForAccess()
        let before = withdrawn.count
        XCTAssertNotNil(rig.inbox.take(id: taken))
        XCTAssertEqual(withdrawn.count, before + 1, "it went: the notice goes")
        // Forget everything.
        _ = try await waitForAccess()
        let wipe = withdrawn.count
        s.forgetPhone()
        XCTAssertEqual(withdrawn.count, wipe + 1, "Forget everything takes the notice back")
    }
}

// MARK: - C10: the wearer's turns through the real server events

private extension CaptureRig {
    /// A new wearer turn as server VAD sends it (its speech start and end, on a new input item). `addressed` false: no
    /// follow-up window or Talk open, so only the name (or the model's answer) makes it addressed.
    @discardableResult
    func speak(addressed: Bool = true) -> String {
        let item = "item_v" + String(UUID().uuidString.prefix(6)).lowercased()
        if addressed {
            h.conversation.addressing.asterFinishedSpeaking(at: h.conversation.now)
        } else {
            h.conversation.addressing.reset()
        }
        h.server(.speechStarted(itemId: item, audioStartMs: nil))
        h.server(.speechStopped(itemId: item, audioEndMs: nil))
        return item
    }

    /// The model's response to the turn begins (VAD's response.created), with its first words if given.
    func respond(_ id: String, saying words: String? = nil) {
        h.server(.responseCreated(responseId: id, metadata: [:]))
        if let words { h.server(.outputTranscriptDelta(responseId: id, delta: words)) }
    }

    /// The turn's transcript lands (handleWearerTranscript).
    func hear(_ text: String, item: String) {
        h.server(.inputTranscriptCompleted(itemId: item, transcript: text))
    }

    /// The model's response ends.
    func finish(_ id: String, status: String = "completed", calls: [RealtimeFunctionCall] = []) {
        h.server(.responseDone(responseId: id, status: status, functionCalls: calls))
    }

    /// The model declined the turn: its response's only call is wait_for_user.
    func decline(_ id: String) {
        finish(id, calls: [RealtimeFunctionCall(callId: "call_wait_" + id, name: "wait_for_user", arguments: "{}", itemId: nil,
                                                responseId: id)])
    }

    /// The response.cancel events sent for `id`.
    func cancels(of id: String) -> Int {
        h.cancels.filter {
            if case .responseCancel(let rid) = $0 { return rid == id }
            return false
        }.count
    }

    /// The server answers the last phone line created (its response created with the router's tag), saying `words` aloud,
    /// then done.
    func answerLine(saying words: String) {
        guard case .responseCreateBody(let body)? = h.creates.last,
              let tag = body["metadata"]?[ScriptedLine.metadataKey]?.stringValue else { return }
        let id = "resp_line_" + String(UUID().uuidString.prefix(6)).lowercased()
        h.server(.responseCreated(responseId: id, metadata: [ScriptedLine.metadataKey: tag]))
        h.server(.outputTranscriptDelta(responseId: id, delta: words))
        h.server(.responseDone(responseId: id, status: "completed", functionCalls: []))
    }
}

/// A camera stop recorded once, during a capture's silent permission check.
@MainActor
private final class OneStop {
    var done = false
}

// MARK: - C11: the capture_event tool path and the capture route's client

private extension CaptureRig {
    /// The session pins capture_event after schedule, as C13's server does with ASTER_CAPTURE_TOOL on (RealtimeClient fills
    /// SessionToolCatalog from session.created and session.updated). `cleanUp` empties it again.
    func pinCaptureEvent() {
        SessionToolCatalog.shared.record([["type": "function", "name": "schedule"], ["type": "function", "name": "capture_event"]])
    }

    /// Aster has just answered with a date ("The hackathon is on Saturday 31 October at 10."): B2's dated answer.
    func afterADatedAnswer() {
        let question = speak()
        respond("resp_a", saying: "The hackathon is on Saturday 31 October at 10.")
        h.server(.outputTranscriptDone(responseId: "resp_a", transcript: "The hackathon is on Saturday 31 October at 10."))
        finish("resp_a")
        hear("When is the hackathon?", item: question)
    }

    /// The model's capture_event call in response `id`: its arguments stream, then the response completes with it.
    func modelCalls(_ arguments: String, response id: String, call callId: String = "call_cap") {
        let call = RealtimeFunctionCall(callId: callId, name: AsterTool.captureEvent.rawValue, arguments: arguments, itemId: nil,
                                        responseId: id)
        h.server(.functionCallArgumentsDone(call))
        finish(id, calls: [call])
    }

    /// C11's fake API: the run reads through the REAL AsterAPI client against the stub server, the two routes wired as
    /// AppModel+Capture's wireCapture wires them (C4's bodies, the phone's zone).
    func useStubAPI() {
        let base = URL(string: "https://stub.aster.invalid/")!
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: base.absoluteString)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CaptureStubURLProtocol.self]
        let api = AsterAPI(baseURL: base, testDevice: device, session: URLSession(configuration: config), log: h.log)
        capture.read = { imageBase64, mime, jobId, at in
            try await api.memoryImport(CaptureRequestBuilder.importBody(imageBase64: imageBase64, mime: mime, jobId: jobId,
                                                                        timezone: TimeZone.current.identifier, at: at))
        }
        capture.readCapture = { imageBase64, mime, jobId, at, want in
            try await api.captureRead(CaptureRequestBuilder.captureBody(imageBase64: imageBase64, mime: mime, jobId: jobId,
                                                                        timezone: TimeZone.current.identifier, at: at, want: want))
        }
    }

    /// The capture route's answer (design §4.3) for one dated event `days` ahead, its year printed.
    func captureAnswer(title: String = "Northbridge Hackathon", inDays days: Int = 10) -> String {
        let day = today.adding(days: days)
        return #"{"document":{"kind":"poster","quality":"ok"},"events":[{"title":"\#(title)","kind":"event","#
            + #""date":{"y":\#(day.year),"m":\#(day.month),"d":\#(day.day),"wd":null,"rel":null},"iso":"\#(day.iso)","#
            + #""start":"10:00","end":"18:00","all_day":false,"place":"Shoreditch Town Hall","#
            + #""evidence":"\#(day.day)/\#(day.month)/\#(day.year) 10AM-6PM","confidence":"high"}],"more":0,"#
            + #""reader":{"model":"gemini-3.8-flash","ms":2140}}"#
    }
}

/// One request as the stub server saw it.
private struct CaptureSeen: @unchecked Sendable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: [String: Any]?
    let timeout: TimeInterval

    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    var bodyKeys: Set<String> { Set(body?.keys.map { $0 } ?? []) }
}

/// The stub server behind the real AsterAPI client (no network): one reply (status, JSON body) per route; a route with no
/// reply answers 404 not_found, as an older server does.
private final class CaptureStubServer: @unchecked Sendable {
    static let shared = CaptureStubServer()
    private let lock = NSLock()
    private var seen: [CaptureSeen] = []
    private var replies: [String: (status: Int, body: String)] = [:]

    func reset(_ replies: [String: (status: Int, body: String)]) {
        lock.withLock {
            seen = []
            self.replies = replies
        }
    }

    func handle(_ request: CaptureSeen) -> (status: Int, body: String) {
        lock.withLock {
            seen.append(request)
            return replies[request.path] ?? (404, #"{"error":{"code":"not_found","message":"That resource is not available."}}"#)
        }
    }

    var requests: [CaptureSeen] { lock.withLock { seen } }
    var paths: [String] { requests.map(\.path) }
}

private final class CaptureStubURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let body = Self.bodyData(request).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let seen = CaptureSeen(method: request.httpMethod ?? "GET", path: url.path, headers: request.allHTTPHeaderFields ?? [:],
                               body: body, timeout: request.timeoutInterval)
        let reply = CaptureStubServer.shared.handle(seen)
        guard let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URLSession hands a custom protocol the body as a stream.
    static func bodyData(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

// MARK: - The responsive landing: a search he asked before his capture is never said over it

/// The merge of the responsive round's bg-search (a finished search is said when the floor frees, led in when he has spoken
/// since) with W2 capture (main 4f20580): his capture holds the lens for its own turn, as its keep rule holds the model's
/// cards off it (`captureCardThisTurn`: its camera, its read, its Add or pick card, its Added card). A search he asked
/// before it that lands meanwhile waits, done on the board, and is said once that card is gone: never over the Add card
/// that asks, never replacing it (his item is not parked). The landing's fix-up (its skeptic's should-fix): in every timing,
/// also when neither his capture's turn nor anything he said since counted as a new request (side talk, a cough), and for
/// a result owed again and a longer look a slow search became; his newer request, a re-ask included, still goes. Through
/// the real controller, router and lens, the capture rig's fakes and a quick route the test holds (HeldQuickRoute).
/// Synthetic words and answers only. Nothing here is hardware-verified.
@MainActor
final class CaptureSearchHoldHostTests: XCTestCase {
    private var route: HeldQuickRoute.Script { HeldQuickRoute.script }

    private func makeRig() async -> CaptureRig {
        HeldQuickRoute.script.reset()
        return await CaptureRig.make(quickStub: HeldQuickRoute.self)
    }

    /// He asks a lookup; the model says "Checking." and calls quick_search once per (call id, query, label), in the same
    /// response; the route holds each.
    private func ask(_ rig: CaptureRig, _ words: String, _ searches: [(id: String, query: String, label: String)],
                     response: String = "resp_ask") async {
        let item = rig.speak()
        rig.respond(response, saying: "Checking.")
        rig.hear(words, item: item)
        rig.finish(response, calls: searches.map {
            RealtimeFunctionCall(callId: $0.id, name: "quick_search", arguments: #"{"query":"\#($0.query)","label":"\#($0.label)"}"#,
                                 itemId: nil, responseId: response)
        })
        func out() -> Bool { searches.allSatisfy { self.route.seenQueries.contains($0.query) } }
        await rig.h.wait { out() }
        XCTAssertTrue(out(), "setup: the searches are out, held at the route")
    }

    /// His capture phrase while the lookup runs: the phone claims the turn and cuts the model's reply (`replySpoke`: it had
    /// begun to speak, so his turn counts as a new one and the result is led in; otherwise it was cut before a word), then
    /// the read's "?" on the time makes the run ask: the Add card.
    private func addThisPoster(_ rig: CaptureRig, replySpoke: Bool) async throws -> String {
        rig.reader.answer = rig.poster(timePrinted: false)
        let item = rig.speak()
        rig.respond("resp_cap", saying: replySpoke ? "One moment. " : nil)
        rig.hear("Aster, add this poster to my calendar", item: item)
        rig.finish("resp_cap", status: "cancelled")
        await rig.h.wait { rig.card?.stage == .confirm }
        XCTAssertEqual(rig.card?.stage, .confirm, "setup: the Add card asks")
        return try XCTUnwrap(rig.cardId)
    }

    /// The results for `word` land (the route answers; the router logs quick_result for each of `calls`), his speech grace
    /// over: at the arrival only his capture can keep the floor (the board's arrival check reads it too).
    private func land(_ rig: CaptureRig, _ word: String, calls: [String]) async {
        rig.h.conversation.turnSpeechEndedAt = rig.h.conversation.now - ResultFloor.speechGrace - 0.1
        route.release(word)
        func landed() -> Bool {
            calls.allSatisfy { call in !rig.h.records("quick_result").filter { $0.data["call_id"] == .string(call) }.isEmpty }
        }
        await rig.h.wait { landed() }
        XCTAssertTrue(landed(), "setup: \(calls) landed")
    }

    /// The floor stays free (his speech grace over) for `seconds` while the router ticks: anything owed would go.
    private func idle(_ rig: CaptureRig, _ seconds: Double = 1.2) async {
        rig.h.conversation.turnSpeechEndedAt = rig.h.conversation.now - ResultFloor.speechGrace - 0.1
        await rig.h.wait(seconds: seconds) { false }
    }

    /// The creates the router sent to deliver results.
    private func resultCreates(_ rig: CaptureRig) -> [ProbeRecord] {
        rig.h.records("tool_create_sent").filter { $0.data["origin"]?.stringValue == "quick_result" }
    }

    private func delivered(_ rig: CaptureRig, _ call: String) -> [ProbeRecord] {
        rig.h.records("quick_delivered").filter { $0.data["call_id"] == .string(call) }
    }

    /// While the Add card asks: nothing said, the card still his, nothing parked, the search done on the board (not given).
    private func assertHeld(_ rig: CaptureRig, addId: String, calls: [String], file: StaticString = #filePath,
                            line: UInt = #line) {
        XCTAssertTrue(resultCreates(rig).isEmpty, "never said while his capture's Add card asks", file: file, line: line)
        for call in calls { XCTAssertTrue(delivered(rig, call).isEmpty, "\(call) not delivered", file: file, line: line) }
        XCTAssertEqual(rig.cardId, addId, "the Add card stays up", file: file, line: line)
        XCTAssertEqual(rig.capture.run?.stage, .deciding, "and still waits for his pinch", file: file, line: line)
        XCTAssertTrue(rig.inbox.items.isEmpty, "his item is not parked", file: file, line: line)
        XCTAssertEqual(rig.h.tools.taskStateCodes.map(\.code), calls.map { _ in TaskStateCode.done },
                       "done on the board, not given yet (the model's Tasks line says so)", file: file, line: line)
    }

    /// His capture's turn had words before the phone's claim cut the reply, so he has said something since the search (bg-search
    /// would lead it in): while the Add card asks, nothing is said and the card stays his. His Cancel takes the card away; the
    /// result is then said once, with its lead-in.
    func testASearchAskedBeforeHisCaptureWaitsForItsAddCardThenIsLedIn() async throws {
        let rig = await makeRig()
        defer { rig.cleanUp() }
        await ask(rig, "Aster, how much is a flat white at Pret?", [("call_pret", "Pret flat white price", "Pret")])
        let addId = try await addThisPoster(rig, replySpoke: true)
        await land(rig, "Pret", calls: ["call_pret"])
        await idle(rig)
        assertHeld(rig, addId: addId, calls: ["call_pret"])
        rig.h.conversation.handle(lensAction: .cancel, frameId: addId, source: .lens)
        await rig.h.wait { !self.resultCreates(rig).isEmpty }
        await idle(rig, 0.5)
        XCTAssertEqual(resultCreates(rig).count, 1, "said once his capture's card is gone")
        XCTAssertEqual(delivered(rig, "call_pret").count, 1)
        XCTAssertEqual(delivered(rig, "call_pret").last?.data["spoken"]?.boolValue, true)
        XCTAssertEqual(delivered(rig, "call_pret").last?.data["lead_in"]?.boolValue, true, "led in: he has spoken since")
        XCTAssertTrue(rig.writer.writes.isEmpty, "his Cancel added nothing")
    }

    /// The other timing: the phone's claim cut the reply before a word, so his capture's turn did not move the search on
    /// (no lead-in). It still waits for the Add card, and for the Added card after his pinch (the capture's turn holds the
    /// lens until its card goes); then it is said once.
    func testASearchAskedBeforeHisCaptureWaitsForTheAddedCardToo() async throws {
        let rig = await makeRig()
        defer { rig.cleanUp() }
        await ask(rig, "Aster, how much is a flat white at Pret?", [("call_pret", "Pret flat white price", "Pret")])
        let addId = try await addThisPoster(rig, replySpoke: false)
        await land(rig, "Pret", calls: ["call_pret"])
        await idle(rig)
        assertHeld(rig, addId: addId, calls: ["call_pret"])
        rig.h.conversation.handle(lensAction: .add, frameId: addId, source: .lens)
        await rig.h.wait { rig.card?.stage == .added }
        let addedId = try XCTUnwrap(rig.cardId)
        XCTAssertEqual(rig.writer.writes.count, 1, "his pinch added it")
        await idle(rig)
        XCTAssertTrue(resultCreates(rig).isEmpty, "never over the Added card of his capture's turn")
        XCTAssertEqual(rig.cardId, addedId, "the Added card (its Undo) stays up")
        rig.h.lens.clearCard(id: addedId, reason: "ttl")
        await rig.h.wait { !self.resultCreates(rig).isEmpty }
        await idle(rig, 0.5)
        XCTAssertEqual(resultCreates(rig).count, 1, "said once the Added card is gone")
        XCTAssertEqual(delivered(rig, "call_pret").last?.data["spoken"]?.boolValue, true)
        XCTAssertEqual(delivered(rig, "call_pret").last?.data["lead_in"]?.boolValue, false, "not led in: no new turn of his")
    }

    /// A comparison asked before his capture: both options land while the Add card asks; nothing is said, no compare card
    /// replaces the Add card. After his Cancel they are said together, once, with the phone's compare card.
    func testAComparisonAskedBeforeHisCaptureIsSaidTogetherAfterItsAddCard() async throws {
        let rig = await makeRig()
        defer { rig.cleanUp() }
        await ask(rig, "Aster, is a flat white cheaper at Pret or at Costa?",
                  [("call_p", "Pret flat white price", "Pret"), ("call_c", "Costa flat white price", "Costa")])
        let addId = try await addThisPoster(rig, replySpoke: true)
        await land(rig, "Pret", calls: ["call_p"])
        await land(rig, "Costa", calls: ["call_c"])
        await idle(rig)
        assertHeld(rig, addId: addId, calls: ["call_p", "call_c"])
        XCTAssertTrue(rig.h.records("quick_group_card").isEmpty, "no compare card over the Add card")
        rig.h.conversation.handle(lensAction: .cancel, frameId: addId, source: .lens)
        await rig.h.wait { !self.resultCreates(rig).isEmpty }
        await idle(rig, 0.5)
        XCTAssertEqual(resultCreates(rig).count, 1, "one reply for the comparison")
        let group = try XCTUnwrap(rig.h.records("quick_delivered").last { $0.data["group"] != nil })
        XCTAssertEqual(group.data["group"]?.intValue, 2, "said together")
        XCTAssertEqual(group.data["spoken"]?.boolValue, true)
        XCTAssertEqual(rig.h.records("quick_group_card").last?.data["sent"]?.boolValue, true, "its compare card goes up now")
    }

    /// Other words after his capture's turn (side talk the model declines) end the capture's own turn, but its Add card still
    /// asks: the search he asked before it still waits, never said over the card; after his Cancel it is said once, led in.
    func testAfterSideTalkTheAddCardStillHoldsTheEarlierSearch() async throws {
        let rig = await makeRig()
        defer { rig.cleanUp() }
        await ask(rig, "Aster, how much is a flat white at Pret?", [("call_pret", "Pret flat white price", "Pret")])
        let addId = try await addThisPoster(rig, replySpoke: true)
        let aside = rig.speak()
        rig.respond("resp_aside")
        rig.hear("Could you pass me the sugar, please?", item: aside)
        rig.decline("resp_aside")
        XCTAssertFalse(rig.h.conversation.captureCardThisTurn, "setup: his capture's own turn is over")
        XCTAssertEqual(rig.cardId, addId, "setup: the Add card still asks")
        await land(rig, "Pret", calls: ["call_pret"])
        await idle(rig)
        assertHeld(rig, addId: addId, calls: ["call_pret"])
        rig.h.conversation.handle(lensAction: .cancel, frameId: addId, source: .lens)
        await rig.h.wait { !self.resultCreates(rig).isEmpty }
        await idle(rig, 0.5)
        XCTAssertEqual(resultCreates(rig).count, 1, "said once the Add card is gone")
        XCTAssertEqual(delivered(rig, "call_pret").last?.data["lead_in"]?.boolValue, true)
    }

    /// The boundary: his newer request while the Add card asks is not held. Its result is said, as main has it (his later
    /// turn's answer replaces the capture's card, and the item waits on the phone); only what he asked before waits.
    func testHisNewerRequestWhileTheAddCardAsksIsSaid() async throws {
        let rig = await makeRig()
        defer { rig.cleanUp() }
        let addId = try await addThisPoster(rig, replySpoke: false)
        await ask(rig, "Aster, how much is a flat white at Costa?", [("call_costa", "Costa flat white price", "Costa")],
                  response: "resp_new")
        XCTAssertEqual(rig.cardId, addId, "setup: the Add card still asks after his newer turn")
        XCTAssertFalse(rig.h.conversation.captureCardThisTurn, "setup: his newer turn is not the capture's")
        await land(rig, "Costa", calls: ["call_costa"])
        await idle(rig)
        XCTAssertEqual(resultCreates(rig).count, 1, "his newer request is answered, Add card or not")
        XCTAssertEqual(delivered(rig, "call_costa").last?.data["spoken"]?.boolValue, true)
        XCTAssertEqual(delivered(rig, "call_costa").last?.data["lead_in"]?.boolValue, false, "it is his current question")
    }

    // MARK: The landing fix-up: what he asked before his capture waits in every timing (the landing skeptic's should-fix)

    /// The creates that gave a result again after its reply was cut off before it was heard.
    private func redeliveries(_ rig: CaptureRig) -> [ProbeRecord] {
        rig.h.records("tool_create_sent").filter { $0.data["origin"]?.stringValue == "result_redelivery" }
    }

    /// Side talk after his capture's turn: the model declines it (wait_for_user), so it is no new request.
    private func sideTalk(_ rig: CaptureRig) {
        let aside = rig.speak()
        rig.respond("resp_aside")
        rig.hear("Is that your coat on the chair over there?", item: aside)
        rig.decline("resp_aside")
    }

    /// The landing skeptic's G1: the phone's claim cut the reply before a word, so his capture's turn did not count as a new
    /// request, and the side talk after it ends the capture's own turn without counting either. The search he asked before
    /// his capture came before the capture's own ask, so it still waits for the Add card; after his Cancel it is said once.
    /// Before, it was said over the Add card and its card replaced it (his item parked on the phone).
    func testAfterAnUncountedCaptureTurnSideTalkLeavesTheEarlierSearchWaiting() async throws {
        let rig = await makeRig()
        defer { rig.cleanUp() }
        await ask(rig, "Aster, how much is a flat white at Pret?", [("call_pret", "Pret flat white price", "Pret")])
        let turns = rig.h.tools.substantiveTurns.count
        let addId = try await addThisPoster(rig, replySpoke: false)
        sideTalk(rig)
        XCTAssertFalse(rig.h.conversation.captureCardThisTurn, "setup: his capture's own turn is over")
        XCTAssertEqual(rig.h.tools.substantiveTurns.count, turns, "setup: nothing since his search counted as a new request")
        XCTAssertEqual(rig.cardId, addId, "setup: the Add card still asks")
        await land(rig, "Pret", calls: ["call_pret"])
        await idle(rig)
        assertHeld(rig, addId: addId, calls: ["call_pret"])
        rig.h.conversation.handle(lensAction: .cancel, frameId: addId, source: .lens)
        await rig.h.wait { !self.resultCreates(rig).isEmpty }
        await idle(rig, 0.5)
        XCTAssertEqual(resultCreates(rig).count, 1, "said once the Add card is gone")
        XCTAssertEqual(delivered(rig, "call_pret").count, 1)
        XCTAssertEqual(delivered(rig, "call_pret").last?.data["spoken"]?.boolValue, true)
        XCTAssertTrue(rig.writer.writes.isEmpty, "his Cancel added nothing")
    }

    /// The landing skeptic's G2: the same timing, then a cough (speech with no words; the model declines it). The search
    /// still waits for the Add card; when the card runs out, his item waits on the phone and the search is said once.
    func testAfterAnUncountedCaptureTurnACoughLeavesTheEarlierSearchWaiting() async throws {
        let rig = await makeRig()
        defer { rig.cleanUp() }
        await ask(rig, "Aster, how much is a flat white at Pret?", [("call_pret", "Pret flat white price", "Pret")])
        let turns = rig.h.tools.substantiveTurns.count
        let addId = try await addThisPoster(rig, replySpoke: false)
        _ = rig.speak()
        rig.respond("resp_cough")
        rig.decline("resp_cough")
        XCTAssertFalse(rig.h.conversation.captureCardThisTurn, "setup: his capture's own turn is over")
        XCTAssertEqual(rig.h.tools.substantiveTurns.count, turns, "setup: nothing since his search counted as a new request")
        XCTAssertEqual(rig.cardId, addId, "setup: the Add card still asks")
        await land(rig, "Pret", calls: ["call_pret"])
        await idle(rig)
        assertHeld(rig, addId: addId, calls: ["call_pret"])
        rig.h.lens.clearCard(id: addId, reason: "ttl")
        await rig.h.wait { !self.resultCreates(rig).isEmpty }
        await idle(rig, 0.5)
        XCTAssertEqual(resultCreates(rig).count, 1, "said once the Add card ran out")
        XCTAssertEqual(delivered(rig, "call_pret").count, 1)
        XCTAssertEqual(rig.inbox.items.count, 1, "his item waits on the phone, as a card that runs out leaves it")
        XCTAssertTrue(rig.writer.writes.isEmpty)
    }

    /// The landing skeptic's should-fix, a result owed again: his capture's phrase starts just as the result's reply is
    /// created, and the server cuts that reply before any of its audio (turn_detected), so the result is owed again. The
    /// claim cuts his capture's reply before a word and side talk follows: nothing he said counted as a new request. The
    /// result owed again waits for the Add card too, and is given once after his Cancel. Before, it was given again over
    /// the Add card.
    func testAResultOwedAgainFromBeforeHisCaptureWaitsForItsAddCard() async throws {
        let rig = await makeRig()
        defer { rig.cleanUp() }
        await ask(rig, "Aster, how much is a flat white at Pret?", [("call_pret", "Pret flat white price", "Pret")])
        let turns = rig.h.tools.substantiveTurns.count
        await land(rig, "Pret", calls: ["call_pret"])
        await rig.h.wait { !self.resultCreates(rig).isEmpty }
        XCTAssertEqual(resultCreates(rig).count, 1, "setup: the result's create")
        rig.respond("resp_result")
        let item = "item_capture"
        rig.h.conversation.addressing.asterFinishedSpeaking(at: rig.h.conversation.now)
        rig.h.server(.speechStarted(itemId: item, audioStartMs: nil))
        rig.h.server(.responseDone(responseId: "resp_result", status: "cancelled", functionCalls: [], reason: "turn_detected"))
        rig.h.server(.speechStopped(itemId: item, audioEndMs: nil))
        XCTAssertFalse(rig.h.records("tool_result_owed_again").isEmpty, "setup: owed again, cut before its audio")
        rig.reader.answer = rig.poster(timePrinted: false)
        rig.respond("resp_cap")
        rig.hear("Aster, add this poster to my calendar", item: item)
        rig.finish("resp_cap", status: "cancelled")
        await rig.h.wait { rig.card?.stage == .confirm }
        let addId = try XCTUnwrap(rig.cardId)
        sideTalk(rig)
        XCTAssertFalse(rig.h.conversation.captureCardThisTurn, "setup: his capture's own turn is over")
        XCTAssertEqual(rig.h.tools.substantiveTurns.count, turns, "setup: nothing since his search counted as a new request")
        await idle(rig, 2)   // past the router's delivery spacing, counted from the first delivery
        XCTAssertTrue(redeliveries(rig).isEmpty, "never given again while the Add card asks")
        XCTAssertEqual(rig.cardId, addId, "the Add card stays up")
        XCTAssertEqual(rig.capture.run?.stage, .deciding, "and still waits for his pinch")
        XCTAssertTrue(rig.inbox.items.isEmpty, "his item is not parked")
        rig.h.conversation.handle(lensAction: .cancel, frameId: addId, source: .lens)
        await rig.h.wait { !self.redeliveries(rig).isEmpty }
        await idle(rig, 0.5)
        XCTAssertEqual(redeliveries(rig).count, 1, "given again once the Add card is gone")
        XCTAssertEqual(resultCreates(rig).count, 1, "never a second fresh delivery")
    }

    /// The landing skeptic's should-fix, a slow search: the server's quick check runs out while the Add card asks and it
    /// becomes a longer look at once (the same ask, asked when its quick check was). The look's answer lands after side
    /// talk, in the timing where nothing he said since counted: it waits for the Add card, and is said once after his
    /// Cancel.
    func testALongerLookOfASearchAskedBeforeHisCaptureWaitsForItsAddCard() async throws {
        let rig = await makeRig()
        defer { rig.cleanUp() }
        route.timeOutOnTheQuickRoute("Pret")
        await ask(rig, "Aster, how much is a flat white at Pret?", [("call_pret", "Pret flat white price", "Pret")])
        let turns = rig.h.tools.substantiveTurns.count
        let addId = try await addThisPoster(rig, replySpoke: false)
        route.release("Pret")
        await rig.h.wait { self.route.seenQueries.count == 2 }
        XCTAssertEqual(rig.h.records("quick_promoted").count, 1, "setup: the quick check became a longer look")
        XCTAssertEqual(route.seenQueries.count, 2, "setup: the longer look is out, held at the route")
        sideTalk(rig)
        XCTAssertFalse(rig.h.conversation.captureCardThisTurn, "setup: his capture's own turn is over")
        XCTAssertEqual(rig.h.tools.substantiveTurns.count, turns, "setup: nothing since his search counted as a new request")
        XCTAssertEqual(rig.cardId, addId, "setup: the Add card still asks")
        let look = TaskItem.promotedPrefix + "call_pret"
        rig.h.conversation.turnSpeechEndedAt = rig.h.conversation.now - ResultFloor.speechGrace - 0.1
        route.release("Pret")
        await rig.h.wait { !rig.h.records("longer_result").isEmpty }
        XCTAssertFalse(rig.h.records("longer_result").isEmpty, "setup: the look's answer landed")
        await idle(rig)
        XCTAssertTrue(resultCreates(rig).isEmpty, "never said while the Add card asks")
        XCTAssertTrue(delivered(rig, look).isEmpty, "\(look) not delivered")
        XCTAssertEqual(rig.cardId, addId, "the Add card stays up")
        XCTAssertEqual(rig.capture.run?.stage, .deciding, "and still waits for his pinch")
        XCTAssertTrue(rig.inbox.items.isEmpty, "his item is not parked")
        rig.h.conversation.handle(lensAction: .cancel, frameId: addId, source: .lens)
        await rig.h.wait { !self.resultCreates(rig).isEmpty }
        await idle(rig, 0.5)
        XCTAssertEqual(resultCreates(rig).count, 1, "said once the Add card is gone")
        XCTAssertEqual(delivered(rig, look).count, 1)
    }

    /// The boundary of the fix-up's rule: he asks the same thing again while the Add card asks (in the timing where his
    /// capture's turn did not count), so it is his newer request: said once, as his current question, as main has it (his
    /// later turn's answer replaces the capture's card). A re-ask moves the search's ask time on, as it moves its turn.
    func testHisReAskWhileTheAddCardAsksIsSaid() async throws {
        let rig = await makeRig()
        defer { rig.cleanUp() }
        await ask(rig, "Aster, how much is a flat white at Pret?", [("call_pret", "Pret flat white price", "Pret")])
        let addId = try await addThisPoster(rig, replySpoke: false)
        await ask(rig, "Aster, what does a flat white cost at Pret again?", [("call_again", "Pret flat white price", "Pret")],
                  response: "resp_again")
        await rig.h.wait { !rig.h.records("quick_same_query").isEmpty }
        XCTAssertEqual(rig.h.records("quick_same_query").count, 1, "setup: the same task, no second search")
        XCTAssertEqual(route.seenQueries.count, 1, "setup: one search at the route")
        XCTAssertEqual(rig.cardId, addId, "setup: the Add card still asks after his re-ask")
        await land(rig, "Pret", calls: ["call_pret"])
        await idle(rig)
        XCTAssertEqual(resultCreates(rig).count, 1, "his re-ask is answered, Add card or not")
        XCTAssertEqual(delivered(rig, "call_pret").count, 1, "once")
        XCTAssertEqual(delivered(rig, "call_pret").last?.data["spoken"]?.boolValue, true)
        XCTAssertEqual(delivered(rig, "call_pret").last?.data["lead_in"]?.boolValue, false, "it is his current question")
    }

    /// The boundary of the fix-up's rule, at the delegate: only the card of a capture he asked for names his ask (its age),
    /// and only while it asks. A parked item the lens offers again on its return is nobody's ask just now: its card names
    /// none, so nothing he asked is held for it by its time.
    func testOnlyHisOwnCapturesAskingCardNamesHisAsk() async throws {
        let rig = await makeRig()
        defer { rig.cleanUp() }
        let c = rig.h.conversation
        XCTAssertNil(c.toolRouterCaptureAskAge(), "no capture: none")
        let addId = try await addThisPoster(rig, replySpoke: true)
        let age = try XCTUnwrap(c.toolRouterCaptureAskAge(), "his capture's Add card asks: the age of his ask")
        XCTAssertTrue((0.0..<30.0).contains(age), "\(age)")
        rig.h.lens.clearCard(id: addId, reason: "ttl")
        await rig.h.wait { rig.inbox.items.count == 1 }
        XCTAssertNil(c.toolRouterCaptureAskAge(), "no card asks: none")
        rig.h.lens.debugForceLostForTests()
        await rig.h.settle(0.2)
        rig.h.lens.debugForceAvailableForTests()
        await rig.h.wait { rig.card?.stage == .confirm && rig.cardId != addId }
        XCTAssertEqual(rig.capture.run?.origin, .reoffer, "setup: the lens offers the parked item again")
        XCTAssertNil(c.toolRouterCaptureAskAge(), "a parked item offered again names no ask of his")
    }
}
