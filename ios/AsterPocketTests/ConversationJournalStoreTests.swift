// s1023 journal J1/J2/J7: the journal's writer (Conversation/Logic/ConversationJournalStore.swift) against a temporary
// folder, through a recording file-system shim that injects failures and records threads and fsyncs. Critique items
// C2, C4, C6, C8, C9, C11, C16 and C22 are pinned here. Every value is made up; nothing is hardware-verified (the
// simulator does not enforce Data Protection).

import XCTest

/// Wraps the real file system; counts calls (with their thread) and can fail writes or replaces.
final class RecordingJournalFS: JournalFileSystem, @unchecked Sendable {
    private let base = LocalJournalFileSystem()
    private let lock = NSLock()
    private var _calls: [(name: String, main: Bool)] = []
    private var _failWrites = false
    private var _failReplace: Set<String> = []

    var calls: [(name: String, main: Bool)] { lock.lock(); defer { lock.unlock() }; return _calls }
    var failWrites: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _failWrites }
        set { lock.lock(); _failWrites = newValue; lock.unlock() }
    }
    /// File names whose atomic replace fails.
    var failReplace: Set<String> {
        get { lock.lock(); defer { lock.unlock() }; return _failReplace }
        set { lock.lock(); _failReplace = newValue; lock.unlock() }
    }
    func count(_ name: String) -> Int { calls.filter { $0.name == name }.count }

    private func note(_ name: String) {
        lock.lock()
        _calls.append((name, Thread.isMainThread))
        lock.unlock()
    }

    func prepareDirectory(_ url: URL) throws { note("prepare"); try base.prepareDirectory(url) }
    func openForAppend(_ url: URL) throws -> FileHandle { note("open"); return try base.openForAppend(url) }
    func write(_ data: Data, to handle: FileHandle) throws {
        note("write")
        if failWrites { throw CocoaError(.fileWriteUnknown) }
        try base.write(data, to: handle)
    }
    func synchronize(_ handle: FileHandle) throws { note("sync"); try base.synchronize(handle) }
    func close(_ handle: FileHandle) { note("close"); base.close(handle) }
    func replace(_ url: URL, with data: Data) throws {
        note("replace")
        if failReplace.contains(url.lastPathComponent) || failReplace.contains("*") { throw CocoaError(.fileWriteUnknown) }
        try base.replace(url, with: data)
    }
    func remove(_ url: URL) throws { note("remove"); try base.remove(url) }
    func read(_ url: URL) -> Data? { note("read"); return base.read(url) }
    func readPrefix(_ url: URL, max: Int) -> Data? { note("readPrefix"); return base.readPrefix(url, max: max) }
    func list(_ directory: URL) -> [URL] { note("list"); return base.list(directory) }
    func size(_ url: URL) -> Int { note("size"); return base.size(url) }
}

/// Probe events the store logged (counts and codes only).
final class JournalEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [(String, JournalFields)] = []
    var events: [(String, JournalFields)] { lock.lock(); defer { lock.unlock() }; return _events }
    func add(_ ev: String, _ data: JournalFields) { lock.lock(); _events.append((ev, data)); lock.unlock() }
    func named(_ ev: String) -> [JournalFields] { events.filter { $0.0 == ev }.map(\.1) }
}

final class JournalTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _now = Date(timeIntervalSince1970: 1_793_000_000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return _now }
    func advance(_ seconds: Double) { lock.lock(); _now = _now.addingTimeInterval(seconds); lock.unlock() }
}

final class ConversationJournalStoreTests: XCTestCase {
    private var dir: URL!
    private var fs: RecordingJournalFS!
    private var events: JournalEventLog!
    private var clock: JournalTestClock!
    private var store: ConversationJournalStore!
    private let context = JournalHeaderContext(build: ["uuid": "aaaabbbb", "version": "0.1.0", "number": "1"],
                                               device: ["model": "iPhone18,1"], settings: ["vad": "semanticAuto"])

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("journal-\(UUID().uuidString)", isDirectory: true)
        fs = RecordingJournalFS()
        events = JournalEventLog()
        clock = JournalTestClock()
        store = makeStore()
        store.setEnabled(true)
    }

    override func tearDown() {
        store.drain()
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func makeStore() -> ConversationJournalStore {
        let events = self.events!, clock = self.clock!
        return ConversationJournalStore(directory: dir, fs: fs, log: { ev, data in events.add(ev, data) }, now: { clock.now })
    }

    // MARK: Helpers

    private func journalFiles() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { JournalFileName.parse($0.lastPathComponent) != nil }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func file(for id: UUID) -> URL? {
        journalFiles().first { $0.lastPathComponent.hasSuffix(JournalFileName.id8(id) + ".jsonl") }
    }

    private func records(_ url: URL?) -> [JournalFields] {
        guard let url, let data = try? Data(contentsOf: url) else { return [] }
        return data.split(separator: 0x0A).compactMap { JSONValue.decode(Data($0))?.objectValue }
    }

    private func text(_ url: URL?) -> String {
        guard let url, let data = try? Data(contentsOf: url) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private func types(_ url: URL?) -> [String] { records(url).compactMap { $0["t"]?.stringValue } }

    @discardableResult
    private func begin(_ id: UUID = UUID(), offRecord: Bool = false, after: String? = nil) -> UUID {
        store.begin(id, at: clock.now, context: context, offRecord: offRecord, after: after)
        return id
    }

    private func say(_ text: String, item: String? = nil, late: Bool = false, addressed: Bool? = true, memo: Bool = false) {
        store.wearer(JournalWearerLine(text: text, item: item, late: late, sideTalk: false, addressed: addressed, memo: memo))
    }

    private func observe(_ ev: String, seq: UInt64, run: String = "boot-fx000001", _ data: JournalFields = [:]) {
        store.observe(ev: ev, run: run, seq: seq, wall: JournalTime.iso(clock.now), data: data)
    }

    private func call(_ name: String, _ id: String, _ args: String, response: String? = "resp_x") -> JournalCall {
        JournalCall(name: name, callId: id, responseId: response, arguments: args)
    }

    // MARK: Files

    func testOneFilePerConversationInTheConversationsFolder() {
        let a = begin()
        say("How much is a flat white at Pret?", item: "item_1")
        store.aster("About four pounds.", response: "resp_1", textOnly: false)
        clock.advance(10)
        store.end(a, at: clock.now)
        clock.advance(10)
        let b = begin()
        say("And the weather tomorrow?")
        store.end(b, at: clock.now)
        store.drain()
        let files = journalFiles()
        XCTAssertEqual(files.count, 2)
        XCTAssertEqual(types(file(for: a)), ["header", "you", "aster", "end"])
        XCTAssertEqual(records(file(for: a)).first?["conversation"]?.stringValue, a.uuidString)
        XCTAssertEqual(records(file(for: b)).first?["conversation"]?.stringValue, b.uuidString)
        XCTAssertEqual(records(file(for: a)).map { $0["seq"]?.intValue ?? -1 }, [0, 1, 2, 3])
        XCTAssertEqual(events.named("journal_begin").count, 2)
        XCTAssertEqual(events.named("journal_end").first?["records"], .int(3))
    }

    func testAppendsAndRewritesRunOffTheMainThread() {
        XCTAssertTrue(Thread.isMainThread)
        let a = begin()
        say("my bike lock is the blue one by the gate")
        store.tool(call("quick_search", "call_1", #"{"query":"bike shops"}"#), output: ["status": "started"], ms: 3, muted: false)
        store.forgetNote("Bike lock is the blue one by the gate")
        store.end(a, at: clock.now)
        let b = begin()
        say("something")
        store.offRecord(b, source: "history")
        store.delete([a])
        store.flush()
        store.drain()
        let calls = fs.calls
        XCTAssertFalse(calls.isEmpty)
        XCTAssertTrue(calls.allSatisfy { !$0.main }, "file I/O on the main thread: \(calls.filter(\.main).map(\.name))")
        XCTAssertGreaterThan(fs.count("replace"), 0, "rewrites ran")
    }

    func testFilesAskForClassCProtectionAndTheFolderIsExcludedFromBackup() throws {
        XCTAssertEqual(LocalJournalFileSystem.protection, .completeUntilFirstUserAuthentication)
        let a = begin()
        store.end(a, at: clock.now)
        store.drain()
        let values = try dir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
        // The simulator does not enforce Data Protection; when it reports the class, it is class C.
        if let url = file(for: a), let p = try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType {
            XCTAssertEqual(p, .completeUntilFirstUserAuthentication)
        }
    }

    // MARK: Failures and crash safety (critique C22, C4)

    func testWriteFailuresAreBufferedAndFlushedInOrder() {
        fs.failWrites = true
        let a = begin()
        say("first")
        say("second")
        say("third")
        store.drain()
        fs.failWrites = false
        say("fourth")
        store.end(a, at: clock.now)
        store.drain()
        let recs = records(file(for: a))
        XCTAssertEqual(recs.map { $0["t"]?.stringValue ?? "" }, ["header", "you", "you", "you", "you", "end"])
        XCTAssertEqual(recs.compactMap { $0["text"]?.stringValue }, ["first", "second", "third", "fourth"])
        XCTAssertEqual(recs.map { $0["seq"]?.intValue ?? -1 }, [0, 1, 2, 3, 4, 5], "in order")
        XCTAssertEqual(events.named("journal_write_failed").count, 1, "once per episode")
        XCTAssertEqual(events.named("journal_write_recovered").first?["flushed"], .int(4))
    }

    func testBufferOverflowLeavesAGapRecord() {
        fs.failWrites = true
        let a = begin()
        for i in 0..<(ConversationJournalStore.maxPending + 10) { say("line \(i)") }
        store.drain()
        fs.failWrites = false
        say("after")
        store.end(a, at: clock.now)
        store.drain()
        let recs = records(file(for: a))
        XCTAssertEqual(recs.first?["t"], "header", "a header is never the line dropped")
        let gap = recs.first { $0["t"] == "gap" }
        XCTAssertEqual(gap?["dropped"], .int(11))
        XCTAssertEqual(gap?["why"], "write_failed")
        XCTAssertFalse(recs.contains { $0["text"] == "line 0" }, "the oldest lines go first")
        XCTAssertTrue(recs.contains { $0["text"] == "line 509" })
    }

    func testTornLastLineIsSkippedAndTheNextRecordStartsOnANewLine() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("conv-20261023T100000Z-0f3a2b1c.jsonl")
        try Data("{\"t\":\"header\",\"seq\":0}\n{\"t\":\"you\",\"te".utf8).write(to: url)
        let local = LocalJournalFileSystem()
        let handle = try local.openForAppend(url)
        try local.write(Data("{\"t\":\"end\",\"seq\":2}\n".utf8), to: handle)
        local.close(handle)
        let lines = String(decoding: try Data(contentsOf: url), as: UTF8.self).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0], "{\"t\":\"header\",\"seq\":0}", "never overwritten from offset 0 (critique C4)")
        XCTAssertNil(JSONValue.decode(Data(lines[1].utf8)), "the torn line stays one bad line")
        XCTAssertEqual(lines[2], "{\"t\":\"end\",\"seq\":2}")
    }

    /// Critique C4: reopening an existing file appends at its end.
    func testReopenAppendsAtTheEnd() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("conv-20261023T100000Z-1f3a2b1c.jsonl")
        try Data("a\nb\n".utf8).write(to: url)
        let local = LocalJournalFileSystem()
        let h = try local.openForAppend(url)
        try local.write(Data("c\n".utf8), to: h)
        local.close(h)
        XCTAssertEqual(String(decoding: try Data(contentsOf: url), as: UTF8.self), "a\nb\nc\n")
    }

    /// Critique C4: a rewrite of the open file (here a forgotten note) never loses the appends after it.
    func testRewriteOfTheOpenFileKeepsLaterAppends() {
        let a = begin()
        say("my bike lock is the blue one by the gate")
        store.forgetNote("Bike lock is the blue one by the gate")
        say("a later line")
        store.end(a, at: clock.now)
        store.drain()
        let recs = records(file(for: a))
        XCTAssertEqual(recs.map { $0["t"]?.stringValue ?? "" }, ["header", "you", "you", "end"])
        XCTAssertEqual(recs[1]["text"], .string(JournalSchema.forgottenToken))
        XCTAssertEqual(recs[2]["text"], "a later line")
    }

    func testFsyncAtBoundariesAndFlushNotPerRecord() {
        let a = begin()
        store.drain()
        let afterHeader = fs.count("sync")
        XCTAssertEqual(afterHeader, 1, "the header is synced")
        for i in 0..<5 { say("line \(i)") }
        store.drain()
        XCTAssertEqual(fs.count("sync"), afterHeader, "never per record")
        observe("conv_connected", seq: 10, ["kind": "cold", "limit_s": 900])
        store.drain()
        XCTAssertEqual(fs.count("sync"), afterHeader + 1, "a session boundary")
        say("more")
        store.flush()
        store.drain()
        XCTAssertEqual(fs.count("sync"), afterHeader + 2, "flush")
        say("first unsynced")
        clock.advance(11)
        say("eleven seconds later")
        store.drain()
        XCTAssertEqual(fs.count("sync"), afterHeader + 3, "at most 10 s after the first unsynced append")
        store.end(a, at: clock.now)
        store.drain()
        XCTAssertEqual(fs.count("sync"), afterHeader + 4, "end")
    }

    // MARK: Off the record (J2)

    func testOffRecordLeavesHeaderAndMarkerOnly() {
        let a = begin()
        say("the side gate opens with the blue fob")
        store.aster("Noted.", response: "resp_1", textOnly: false)
        store.offRecord(a, source: "history")
        store.drain()
        XCTAssertEqual(types(file(for: a)), ["header", "off_record"])
        XCTAssertFalse(text(file(for: a)).contains("blue fob"))
        XCTAssertEqual(events.named("journal_off_record").first?["removed"], .int(2))
    }

    func testNothingIsWrittenWhileOffTheRecordExceptTheEnd() {
        let a = begin()
        store.offRecord(a, source: "voice_no_vault")
        say("this must not be kept")
        store.aster("Nor this.", response: "resp_2", textOnly: false)
        store.tool(call("quick_search", "call_2", #"{"query":"private thing"}"#), output: ["status": "started"], ms: 1, muted: false)
        store.card(kind: "fact", summary: "private card", sent: true, at: clock.now)
        store.sources([JournalLink(title: "x", url: "https://example.com")])
        observe("conv_pause", seq: 20, ["cause": "userPause"])
        store.end(a, at: clock.now)
        store.drain()
        XCTAssertEqual(types(file(for: a)), ["header", "off_record", "end"])
        XCTAssertFalse(text(file(for: a)).contains("private"))
        XCTAssertEqual(records(file(for: a)).first { $0["t"] == "off_record" }?["source"], "voice_no_vault")
    }

    /// Critique C4: lines a failed write kept in RAM go too.
    func testOffRecordAlsoDropsBufferedRecords() {
        fs.failWrites = true
        let a = begin()
        say("the safe code is behind the clock")
        store.offRecord(a, source: "history")
        store.drain()
        fs.failWrites = false
        store.end(a, at: clock.now)
        store.drain()
        XCTAssertFalse(text(file(for: a)).contains("clock"))
        XCTAssertFalse(types(file(for: a)).contains("you"))
    }

    /// A conversation that continues an off-the-record one (critique C12) starts with the marker.
    func testBeginOffTheRecordWritesTheMarkerAndNothingElse() {
        let a = begin(offRecord: true, after: "forget_conversation")
        say("still off the record")
        store.end(a, at: clock.now)
        store.drain()
        XCTAssertEqual(types(file(for: a)), ["header", "off_record", "end"])
        XCTAssertEqual(records(file(for: a)).first?["after"], "forget_conversation")
        XCTAssertTrue(store.loadedState().offRecord.contains(a), "History keeps this id: an unfinished backfill skips it")
    }

    // MARK: Deletes and forgets (J2)

    func testDeleteRemovesOnlyThatConversation() {
        let a = begin()
        say("first conversation")
        store.end(a, at: clock.now)
        let b = begin()
        say("second conversation")
        store.end(b, at: clock.now)
        store.delete([a])
        store.drain()
        XCTAssertNil(file(for: a))
        XCTAssertNotNil(file(for: b))
        XCTAssertEqual(events.named("journal_deleted").first?["count"], .int(1))
    }

    func testDeleteAllRemovesEveryConversationAndFinishesTheBackfill() {
        for _ in 0..<3 {
            let id = begin()
            say("hello")
            store.end(id, at: clock.now)
        }
        store.delete(nil)
        store.drain()
        XCTAssertTrue(journalFiles().isEmpty)
        XCTAssertTrue(store.loadedState().finished, "Clear all: nothing comes back through the backfill")
        XCTAssertEqual(events.named("journal_deleted").first?["all"], .bool(true))
    }

    func testDeleteWorksWhileTheJournalIsOff() {
        let a = begin()
        store.end(a, at: clock.now)
        store.setEnabled(false)
        store.delete([a])
        store.drain()
        XCTAssertNil(file(for: a))
    }

    func testForgottenNoteRedactsGroundingFieldsInEveryFile() {
        let a = begin()
        say("my bike lock is the blue one by the gate")
        say("what's the weather tomorrow")
        store.end(a, at: clock.now)
        let b = begin()
        // An answer card that repeats the note (memory cards keep no note text at all, s1023 review).
        store.card(kind: "answer", summary: "Bike lock is the blue one by the gate", sent: true, at: clock.now)
        store.end(b, at: clock.now)
        store.forgetNote("Bike lock is the blue one by the gate")
        store.drain()
        let ra = records(file(for: a)), rb = records(file(for: b))
        XCTAssertEqual(ra[1]["text"], .string(JournalSchema.forgottenToken))
        XCTAssertEqual(ra[1]["forgotten"], .bool(true))
        XCTAssertEqual(ra[2]["text"], "what's the weather tomorrow", "unrelated lines untouched")
        XCTAssertEqual(rb[1]["summary"], .string(JournalSchema.forgottenToken))
        XCTAssertEqual(events.named("journal_redacted").first?["files"], .int(2))
        XCTAssertEqual(events.named("journal_redacted").first?["records"], .int(2))
    }

    func testUndoForgetRestoresTheRedactedText() {
        let a = begin()
        say("my bike lock is the blue one by the gate")
        store.end(a, at: clock.now)
        store.forgetNote("Bike lock is the blue one by the gate")
        store.undoForgetNote("Bike lock is the blue one by the gate")
        store.drain()
        XCTAssertEqual(records(file(for: a))[1]["text"], "my bike lock is the blue one by the gate")
        XCTAssertNil(records(file(for: a))[1]["forgotten"])
        XCTAssertEqual(events.named("journal_restored").first?["records"], .int(1))
    }

    /// s1023 review: memory cards show a note's own text; the journal keeps their kind, `sent` and length only.
    func testMemoryCardsKeepNoNoteText() {
        let a = begin()
        store.card(kind: "memory_saved", summary: "Bike lock is the blue one by the gate", sent: true, at: clock.now)
        store.card(kind: "memory", summary: "Gym is on Tuesdays", sent: false, at: clock.now)
        store.card(kind: "fact", summary: "£3.95 · Pret flat white", sent: true, at: clock.now)
        store.end(a, at: clock.now)
        store.drain()
        let cards = records(file(for: a)).filter { $0["t"] == "card" }
        XCTAssertEqual(cards.map { $0["kind"] }, ["memory_saved", "memory", "fact"])
        XCTAssertNil(cards[0]["summary"])
        XCTAssertEqual(cards[0]["len"], .int(37))
        XCTAssertEqual(cards[1]["sent"], .bool(false))
        XCTAssertEqual(cards[2]["summary"], "£3.95 · Pret flat white", "other cards keep their summary")
        XCTAssertFalse(text(file(for: a)).contains("blue one"))
        XCTAssertFalse(text(file(for: a)).contains("Tuesdays"))
    }

    /// s1023 review: a voice forget. Its own wearer line grounds the note, so its turn is forgotten; the Forgotten card,
    /// the forget call and Aster's "Done" are written after the redaction and are forgotten too, and an earlier turn's
    /// echo goes with its wearer line. The Undo brings every one of them back.
    func testRecordsAfterAVoiceForgetAreForgottenTooAndTheUndoRestoresThem() {
        let note = "Gym locker is 214"
        // The conversation id holds the note's digits, as a random one sometimes does: the header writes it, so "214" is
        // looked for in the records' words, not over the whole file.
        let a = begin(UUID(uuidString: "00000214-0000-4000-8000-000000000214")!)
        say("my gym locker is 214", item: "item_1")
        store.aster("Got it, number 214.", response: "resp_1", textOnly: false)
        say("forget that my gym locker is 214", item: "item_2")
        store.forgetNote(note)
        store.card(kind: "memory_forgotten", summary: note, sent: true, at: clock.now)
        store.tool(call("forget", "call_f", #"{"query":"gym locker 214"}"#, response: "resp_2"), output: ["ok": true], ms: 2,
                   muted: false)
        store.aster("Done, I've forgotten your locker.", response: "resp_3", textOnly: false)
        say("what's the weather tomorrow", item: "item_3")
        store.aster("Sunny and mild.", response: "resp_4", textOnly: false)
        store.drain()
        let body = text(file(for: a))
        let recs = records(file(for: a))
        let words = recs.flatMap { r in
            ["text", "summary", "args", "args_raw", "out"].flatMap { r[$0].map(JournalMasking.stringLeaves) ?? [] }
        }
        XCTAssertTrue(words.contains("Sunny and mild."), "\(words)")
        XCTAssertFalse(words.contains { $0.contains("214") }, body)
        XCTAssertFalse(body.contains("locker"), body)
        let forgotten = recs.filter { $0["forgotten"] == .bool(true) }
        XCTAssertEqual(forgotten.map { $0["t"]?.stringValue ?? "" }, ["you", "aster", "you", "tool", "aster"])
        let card = recs.first { $0["t"] == "card" }
        XCTAssertEqual(card?["len"], .int(17), "no note text in the card")
        XCTAssertTrue(body.contains("what's the weather tomorrow"), "the next turn is clear")
        XCTAssertTrue(body.contains("Sunny and mild."))
        store.undoForgetNote(note)
        store.end(a, at: clock.now)
        store.drain()
        let restored = text(file(for: a))
        XCTAssertTrue(restored.contains("Got it, number 214."))
        XCTAssertTrue(restored.contains("Done, I've forgotten your locker."), "written after the forget, restored by its Undo")
        XCTAssertTrue(restored.contains("gym locker 214"))
    }

    /// s1023 review (the history track's R2 turn rule): a forgotten wearer line takes its turn with it: Aster's echo,
    /// the lookup's arguments and its result, which lands after the next wearer line.
    func testAForgottenTurnTakesItsEchoAndLookupsWithIt() {
        let r = QuickSearchResult(answer: "Plenty of vegetables, fewer refined carbs.", facts: ["Walk daily"], unsure: false,
                                  sources: [], live: false, searched: true, model: "stub", serviceTier: nil, elapsedMs: 3_000)
        let a = begin()
        say("I was diagnosed with type 2 diabetes last week", item: "item_1")
        store.aster("That's a lot to take in; diet and walking help a lot.", response: "resp_1", textOnly: false)
        store.tool(call("quick_search", "call_d", #"{"query":"what to eat"}"#, response: "resp_1"),
                   output: ["status": "started"], ms: 2, muted: false)
        say("what's on at the cinema", item: "item_2")
        store.result(callId: "call_d", query: "what to eat", result: r)
        store.aster("Two films tonight.", response: "resp_2", textOnly: false)
        store.end(a, at: clock.now)
        store.forgetNote("Diagnosed with type 2 diabetes")
        store.drain()
        let body = text(file(for: a))
        for gone in ["diabetes", "a lot to take in", "what to eat", "vegetables", "Walk daily"] {
            XCTAssertFalse(body.contains(gone), gone)
        }
        XCTAssertTrue(body.contains("what's on at the cinema"))
        XCTAssertTrue(body.contains("Two films tonight."))
        XCTAssertEqual(events.named("journal_redacted").first?["records"], .int(4))
    }

    // MARK: Routing

    func testRecordsForUnknownOrEndedConversationsAreDroppedAndCounted() {
        say("before any conversation")
        let a = begin()
        store.end(a, at: clock.now)
        say("after the end")
        let b = begin()
        store.end(b, at: clock.now)
        store.drain()
        XCTAssertFalse(journalFiles().contains { text($0).contains("before any") || text($0).contains("after the end") })
        let orphans = events.named("journal_end").compactMap { $0["orphans"]?.intValue }.reduce(0, +)
        XCTAssertEqual(orphans, 2)
    }

    /// Critique C11: a result goes to the conversation that made the call; after "forget this conversation" it goes nowhere.
    func testLateResultGoesToTheConversationThatMadeTheCall() {
        let r = QuickSearchResult(answer: "Flights start at £89.", facts: [], unsure: false, sources: [], live: false,
                                  searched: true, model: "stub", serviceTier: nil, elapsedMs: 4_000)
        let a = begin()
        store.tool(call("quick_search", "call_a", #"{"query":"flights"}"#), output: ["status": "started"], ms: 2, muted: false)
        store.delete([a])
        let b = begin(after: "forget_conversation")
        store.result(callId: "call_a", query: "flights", result: r)
        store.tool(call("quick_search", "call_b", #"{"query":"trains"}"#), output: ["status": "started"], ms: 2, muted: false)
        store.result(callId: "call_b", query: "trains", result: r)
        observe("quick_result", seq: 30, ["call_id": "call_a", "ok": true, "ms": 4100])
        store.end(b, at: clock.now)
        store.drain()
        let rb = records(file(for: b))
        XCTAssertEqual(rb.filter { $0["t"] == "result" }.map { $0["call"] }, ["call_b"], "the forgotten conversation's result is dropped")
        XCTAssertFalse(rb.contains { $0["t"] == "event" && $0["data"]?["call_id"] == "call_a" })
    }

    /// A slow call (a look, a card, a picture) of a response that ended before "forget this conversation" finishes in the
    /// new conversation's time: neither it nor its later result is written into the new file.
    func testASlowCallOfAForgottenConversationStaysOutOfTheNextOne() {
        let r = QuickSearchResult(answer: "Ferries leave at 9:10.", facts: [], unsure: false, sources: [], live: false,
                                  searched: true, model: "stub", serviceTier: nil, elapsedMs: 3_000)
        let a = begin()
        store.response(JournalResponse(id: "resp_a", status: "completed", reason: nil, origin: "voice", item: "item_a",
                                       answered: true, sideTalk: false, hadAudio: false, calls: [], replyText: ""))
        store.delete([a])
        let b = begin(after: "forget_conversation")
        store.tool(call("quick_search", "call_slow", #"{"query":"ferry to the island"}"#, response: "resp_a"),
                   output: ["status": "started"], ms: 900, muted: false)
        store.result(callId: "call_slow", query: "ferry to the island", result: r)
        store.tool(call("quick_search", "call_b", #"{"query":"trains"}"#, response: "resp_b"), output: ["status": "started"],
                   ms: 2, muted: false)
        store.end(b, at: clock.now)
        store.drain()
        XCTAssertFalse(text(file(for: b)).contains("island"))
        XCTAssertEqual(records(file(for: b)).filter { $0["t"] == "tool" }.map { $0["call"] }, ["call_b"])
        XCTAssertTrue(records(file(for: b)).filter { $0["t"] == "result" }.isEmpty)
    }

    /// Off the record the response is still claimed: its slow call never lands in the conversation that began after it.
    func testASlowCallOfAnOffTheRecordConversationStaysOutOfTheNextOne() {
        let a = begin()
        store.offRecord(a, source: "history")
        store.claimResponse("resp_off")
        store.end(a, at: clock.now)
        let b = begin()
        store.tool(call("remember", "call_off", #"{"fact":"the alarm panel is behind the boiler"}"#, response: "resp_off"),
                   output: ["saved": true], ms: 800, muted: true)
        store.end(b, at: clock.now)
        store.drain()
        XCTAssertFalse(text(file(for: b)).contains("boiler"))
        XCTAssertEqual(types(file(for: b)), ["header", "end"])
    }

    /// A renewal mutes the old call's outputs but the conversation goes on: its calls are kept there, marked muted.
    func testAMutedCallOfTheSameConversationIsKept() {
        let a = begin()
        store.response(JournalResponse(id: "resp_1", status: "completed", reason: nil, origin: "voice", item: "item_1",
                                       answered: true, sideTalk: false, hadAudio: false, calls: [], replyText: ""))
        store.tool(call("show_card", "call_card", #"{"kind":"fact","value":"9:10"}"#, response: "resp_1"),
                   output: ["shown": true], ms: 300, muted: true)
        store.end(a, at: clock.now)
        store.drain()
        let tool = records(file(for: a)).first { $0["t"] == "tool" }
        XCTAssertEqual(tool?["call"], "call_card")
        XCTAssertEqual(tool?["muted"], .bool(true))
    }

    func testProbeRunChangeMidConversationWritesARunRecord() {
        store.setProbePosition(run: "boot-fx000001", seq: 5)
        let a = begin()
        observe("conv_pause", seq: 20, run: "boot-fx000002", ["cause": "userPause"])
        store.end(a, at: clock.now)
        store.drain()
        let recs = records(file(for: a))
        XCTAssertEqual(recs.first?["run"], "boot-fx000001")
        XCTAssertEqual(recs.map { $0["t"]?.stringValue ?? "" }, ["header", "run", "event", "end"])
        XCTAssertEqual(recs[1]["run"], "boot-fx000002")
        XCTAssertEqual(recs[2]["pseq"], .int(20), "a mirrored event points at its own probe record")
    }

    /// Before the probe's first record its run is "none": the header says unknown (null) and the first record's run
    /// follows as a `run` record, so a reader never looks for a boot called "none".
    func testHeaderRunIsUnknownBeforeTheFirstProbeRecord() {
        let a = begin()
        observe("conv_session_start", seq: 2, run: "boot-fx000003", ["source": "phoneApp"])
        store.end(a, at: clock.now)
        store.drain()
        let recs = records(file(for: a))
        XCTAssertEqual(recs.first?["run"], .null)
        XCTAssertEqual(recs.map { $0["t"]?.stringValue ?? "" }, ["header", "run", "event", "end"])
        XCTAssertEqual(recs[1]["run"], "boot-fx000003")
    }

    /// History's `begin` ends the previous conversation first: the late close on the queue must not stop the observer
    /// for the conversation that began after it.
    func testAnEndFollowedByABeginKeepsTheNewConversationObserved() {
        store.setProbePosition(run: "boot-fx000001", seq: 1)
        let a = begin()
        store.end(a, at: clock.now)
        let b = begin()
        store.drain()
        observe("conv_pause", seq: 70, ["cause": "userPause"])
        store.end(b, at: clock.now)
        store.drain()
        XCTAssertEqual(types(file(for: b)), ["header", "event", "end"])
    }

    /// Off the record after the journal was switched off mid-conversation: the closed file is emptied too.
    func testOffRecordOfAClosedFileKeepsOnlyTheHeaderAndMarker() {
        let a = begin()
        say("the side door code is under the mat")
        store.setEnabled(false)
        store.offRecord(a, source: "history")
        store.drain()
        XCTAssertEqual(types(file(for: a)), ["header", "off_record"])
        XCTAssertFalse(text(file(for: a)).contains("side door"))
    }

    func testDisabledStoreWritesNothingAndKeepsFiles() {
        let a = begin()
        store.end(a, at: clock.now)
        store.setEnabled(false)
        let b = begin()
        say("not kept")
        store.end(b, at: clock.now)
        store.drain()
        XCTAssertNotNil(file(for: a))
        XCTAssertNil(file(for: b))
    }

    // MARK: Responses and calls (critique C2, C8)

    /// Critique C2: in a split turn (a fragment barges in before item A's response is done) the cancelled response
    /// belongs to A, not to the controller's current item B.
    func testResponseItemComesFromTheProbeOrderInASplitTurn() {
        let a = begin()
        observe("rt_server", seq: 862, ["type": "input_audio_buffer.speech_stopped", "item_id": "item_A"])
        observe("rt_server", seq: 867, ["type": "response.created", "response_id": "resp_1"])
        observe("tool_response_origin", seq: 868, ["origin": "wearer_voice", "response_id": "resp_1"])
        observe("rt_server", seq: 869, ["type": "input_audio_buffer.speech_started", "item_id": "item_B"])
        store.response(JournalResponse(id: "resp_1", status: "cancelled", reason: "turn_detected", origin: "voice", item: "item_B",
                                       answered: false, sideTalk: false, hadAudio: false, calls: [], replyText: ""))
        observe("rt_server", seq: 880, ["type": "input_audio_buffer.speech_stopped", "item_id": "item_B"])
        observe("rt_server", seq: 881, ["type": "response.created", "response_id": "resp_2"])
        store.response(JournalResponse(id: "resp_2", status: "completed", reason: nil, origin: "voice", item: "item_B",
                                       answered: true, sideTalk: false, hadAudio: true, calls: [], replyText: ""))
        store.end(a, at: clock.now)
        store.drain()
        let responses = records(file(for: a)).filter { $0["t"] == "response" }
        XCTAssertEqual(responses.map { $0["item"] }, ["item_A", "item_B"])
        XCTAssertEqual(responses.first?["reason"], "turn_detected")
    }

    func testPhoneResultResponseHasNoItem() {
        let a = begin()
        observe("rt_server", seq: 1, ["type": "input_audio_buffer.speech_stopped", "item_id": "item_B"])
        observe("rt_server", seq: 2, ["type": "response.created", "response_id": "resp_3"])
        observe("tool_response_origin", seq: 3, ["origin": "phone:tools", "response_id": "resp_3"])
        store.response(JournalResponse(id: "resp_3", status: "completed", reason: nil, origin: "phone", item: "item_B",
                                       answered: true, sideTalk: false, hadAudio: true, calls: [], replyText: ""))
        store.end(a, at: clock.now)
        store.drain()
        XCTAssertEqual(records(file(for: a)).first { $0["t"] == "response" }?["item"], .null)
    }

    /// Critique C8: the arguments of a call in a cancelled response are kept, exactly once (the phone's re-run is an event).
    func testCancelledResponseCallArgsAppearExactlyOnce() {
        let a = begin()
        let research = call("research", "call_r", #"{"query":"trains Leeds to York on the morning of 12 March"}"#, response: "resp_9")
        store.response(JournalResponse(id: "resp_9", status: "cancelled", reason: "turn_detected", origin: "voice", item: "item_A",
                                       answered: false, sideTalk: false, hadAudio: false, calls: [research], replyText: ""))
        observe("tool_rerun", seq: 40, ["name": "research", "call_id": "call_r", "started": true])
        store.end(a, at: clock.now)
        store.drain()
        let body = text(file(for: a))
        XCTAssertEqual(body.components(separatedBy: "Leeds to York").count - 1, 1)
        let dropped = records(file(for: a)).first { $0["t"] == "call" }
        XCTAssertEqual(dropped?["dropped"], "response_cancelled")
        XCTAssertEqual(records(file(for: a)).first { $0["t"] == "event" }?["ev"], "tool_rerun")
    }

    func testPartialReplyIsWrittenOnceWhenNoTranscriptCame() {
        let a = begin()
        store.response(JournalResponse(id: "resp_p", status: "cancelled", reason: "turn_detected", origin: "voice", item: nil,
                                       answered: true, sideTalk: false, hadAudio: true, calls: [], replyText: "It is about"))
        store.aster("The full reply.", response: "resp_q", textOnly: false)
        store.response(JournalResponse(id: "resp_q", status: "completed", reason: nil, origin: "voice", item: nil,
                                       answered: true, sideTalk: false, hadAudio: true, calls: [], replyText: "The full reply."))
        store.end(a, at: clock.now)
        store.drain()
        let asters = records(file(for: a)).filter { $0["t"] == "aster" }
        XCTAssertEqual(asters.count, 2)
        XCTAssertEqual(asters.first { $0["response"] == "resp_p" }?["partial"], .bool(true))
        XCTAssertNil(asters.first { $0["response"] == "resp_q" }?["partial"])
    }

    func testLateUnansweredLineKeepsUnknownAddressed() {
        let a = begin()
        say("a long request the fragment cut", item: "item_A", late: true, addressed: nil)
        store.end(a, at: clock.now)
        store.drain()
        let you = records(file(for: a)).first { $0["t"] == "you" }
        XCTAssertEqual(you?["addressed"], .null)
        XCTAssertEqual(you?["late"], .bool(true))
    }

    func testSpokeTimesComeFromTheServerEvents() {
        let a = begin()
        observe("rt_server", seq: 1, ["type": "input_audio_buffer.speech_started", "item_id": "item_1"])
        clock.advance(2)
        observe("rt_server", seq: 2, ["type": "input_audio_buffer.speech_stopped", "item_id": "item_1"])
        observe("rt_server", seq: 3, ["type": "output_audio_buffer.started", "response_id": "resp_1"])
        say("hello there", item: "item_1")
        store.aster("Hi.", response: "resp_1", textOnly: false)
        store.end(a, at: clock.now)
        store.drain()
        let recs = records(file(for: a))
        XCTAssertNotNil(recs.first { $0["t"] == "you" }?["spoke"]?.stringValue)
        XCTAssertNotNil(recs.first { $0["t"] == "you" }?["spoke_end"]?.stringValue)
        XCTAssertNotNil(recs.first { $0["t"] == "aster" }?["audio_at"]?.stringValue)
        XCTAssertFalse(recs.contains { $0["ev"] == "rt_server" }, "server timing is never written as records")
    }

    // MARK: Privacy (critique C6, C7, C9)

    /// Critique C6: the transcript often lands after the memory call; the call's arguments are privatised in place.
    func testPrivateLineAfterTheMemoryCallPrivatisesItsArgs() {
        let a = begin()
        store.tool(call("remember", "call_m", #"{"fact":"Spare key is under the green pot"}"#), output: ["saved": true],
                   ms: 4, muted: false)
        say("remember privately that the spare key is under the green pot")
        say("thanks")
        store.end(a, at: clock.now)
        store.drain()
        XCTAssertFalse(text(file(for: a)).contains("green pot"))
        let tool = records(file(for: a)).first { $0["t"] == "tool" }
        XCTAssertEqual(tool?["args"]?["fact"], .string(JournalSchema.privateToken))
        XCTAssertEqual(records(file(for: a)).last { $0["t"] == "you" }?["text"], "thanks", "later appends survive the rewrite")
    }

    /// The Undo of a forget never brings back a memory call that became private after the forget.
    func testUndoForgetNeverRestoresACallThatBecamePrivate() {
        let a = begin()
        store.tool(call("remember", "call_m", #"{"fact":"Spare key is under the green pot"}"#), output: ["saved": true],
                   ms: 4, muted: false)
        store.forgetNote("Spare key is under the green pot")
        say("remember privately that the spare key is under the green pot")
        store.undoForgetNote("Spare key is under the green pot")
        store.end(a, at: clock.now)
        store.drain()
        XCTAssertFalse(text(file(for: a)).contains("green pot"))
        XCTAssertEqual(records(file(for: a)).first { $0["t"] == "tool" }?["private"], .bool(true))
    }

    /// S1023 fix privacy#3: Aster's reply in a "remember privately" turn is `[private]` with its length, like the
    /// wearer's line (the extractor and RECENT CONVERSATION already withhold it); the next turn is clear again.
    func testAstersReplyInARememberPrivatelyTurnIsPrivate() {
        let reply = "Okay, I'll keep your Monday lawyer appointment private."
        let a = begin()
        say("remember privately that I'm seeing a lawyer on Monday", item: "item_1")
        store.aster(reply, response: "resp_1", textOnly: false)
        clock.advance(61)
        say("what's the weather tomorrow", item: "item_2")
        store.aster("Sunny and mild.", response: "resp_2", textOnly: false)
        store.end(a, at: clock.now)
        store.drain()
        let body = text(file(for: a))
        XCTAssertFalse(body.contains("lawyer"), body)
        XCTAssertFalse(body.contains("Monday"), body)
        let asters = records(file(for: a)).filter { $0["t"] == "aster" }
        XCTAssertEqual(asters.first?["text"], .string(JournalSchema.privateToken))
        XCTAssertEqual(asters.first?["private"], .bool(true))
        XCTAssertEqual(asters.first?["len"], .int(reply.count))
        XCTAssertEqual(asters.first?["response"], "resp_1")
        XCTAssertEqual(asters.last?["text"], "Sunny and mild.", "the next turn is clear")
        XCTAssertNil(asters.last?["private"])
    }

    /// S1023 fix privacy#3: Aster's transcript often lands before the wearer's (here a late one): the private line
    /// privatises the Aster records already written in its window, in place.
    func testAPrivateLineThatLandsAfterAstersReplyPrivatisesIt() {
        let reply = "Okay, I'll keep your Monday lawyer appointment private."
        let a = begin()
        store.aster(reply, response: "resp_1", textOnly: false)
        say("remember privately that I'm seeing a lawyer on Monday", item: "item_1", late: true)
        // A late line never starts a turn of its own: the window keeps the next reply private.
        store.aster("The lawyer on Monday stays between us.", response: "resp_2", textOnly: false)
        say("thanks", item: "item_2")
        store.end(a, at: clock.now)
        store.drain()
        XCTAssertFalse(text(file(for: a)).contains("lawyer"))
        let asters = records(file(for: a)).filter { $0["t"] == "aster" }
        XCTAssertEqual(asters.map { $0["private"] }, [.bool(true), .bool(true)])
        let aster = asters.first
        XCTAssertEqual(aster?["text"], .string(JournalSchema.privateToken))
        XCTAssertEqual(aster?["len"], .int(reply.count))
        XCTAssertEqual(records(file(for: a)).last { $0["t"] == "you" }?["text"], "thanks", "later appends survive the rewrite")
        XCTAssertEqual(events.named("journal_privatised").first?["records"], .int(1))
    }

    /// S1023 fix privacy#3: the reply so far, written at response.done when no transcript came, follows the same rule,
    /// whether the private line came first or lands after it.
    func testAPartialReplyInAPrivateTurnIsPrivate() {
        let first = "Okay, I'll keep your Monday lawyer", second = "Your spare key is under the green pot"
        let a = begin()
        say("remember privately that I'm seeing a lawyer on Monday", item: "item_1")
        store.response(JournalResponse(id: "resp_p", status: "cancelled", reason: "turn_detected", origin: "voice", item: "item_1",
                                       answered: true, sideTalk: false, hadAudio: true, calls: [], replyText: first))
        store.end(a, at: clock.now)
        clock.advance(300)
        let b = begin()
        store.response(JournalResponse(id: "resp_q", status: "cancelled", reason: "turn_detected", origin: "voice", item: "item_9",
                                       answered: true, sideTalk: false, hadAudio: true, calls: [], replyText: second))
        say("remember privately that the spare key is under the green pot", item: "item_9", late: true)
        store.end(b, at: clock.now)
        store.drain()
        for (id, len) in [(a, first.count), (b, second.count)] {
            XCTAssertFalse(text(file(for: id)).contains("lawyer"))
            XCTAssertFalse(text(file(for: id)).contains("green pot"))
            let partial = records(file(for: id)).first { $0["t"] == "aster" }
            XCTAssertEqual(partial?["partial"], .bool(true))
            XCTAssertEqual(partial?["text"], .string(JournalSchema.privateToken))
            XCTAssertEqual(partial?["private"], .bool(true))
            XCTAssertEqual(partial?["len"], .int(len))
        }
    }

    /// S1023 fix privacy#3: side talk never ends a private turn; a response that answers the private item stays private
    /// past the window; the next wearer line for Aster ends the turn.
    func testAPrivateTurnLastsUntilTheNextWearerLineAndFollowsItsItem() {
        let a = begin()
        observe("rt_server", seq: 1, ["type": "input_audio_buffer.speech_stopped", "item_id": "item_1"])
        observe("rt_server", seq: 2, ["type": "response.created", "response_id": "resp_1"])
        say("remember privately that I'm seeing a lawyer on Monday", item: "item_1")
        store.wearer(JournalWearerLine(text: "hang on, the bus is here", item: "item_2", late: false, sideTalk: true,
                                       addressed: false, memo: false))
        clock.advance(61)
        store.aster("Your Monday lawyer appointment is noted.", response: "resp_9", textOnly: false)
        say("what's the weather tomorrow", item: "item_3")
        observe("rt_server", seq: 3, ["type": "input_audio_buffer.speech_stopped", "item_id": "item_3"])
        observe("rt_server", seq: 4, ["type": "response.created", "response_id": "resp_3"])
        clock.advance(61)
        store.aster("I'll keep the lawyer on Monday to myself.", response: "resp_1", textOnly: false)
        store.aster("Sunny and mild.", response: "resp_3", textOnly: false)
        store.end(a, at: clock.now)
        store.drain()
        let asters = records(file(for: a)).filter { $0["t"] == "aster" }
        XCTAssertEqual(asters.map { $0["private"] == .bool(true) }, [true, true, false])
        XCTAssertFalse(text(file(for: a)).contains("lawyer"))
        XCTAssertEqual(asters.last?["text"], "Sunny and mild.")
    }

    /// S1023 fix privacy#3: the Undo of a forget never brings back an Aster line that became private after the forget.
    func testUndoForgetNeverRestoresAnAsterLineThatBecamePrivate() {
        let a = begin()
        store.aster("Your spare key is under the green pot, noted.", response: "resp_1", textOnly: false)
        store.forgetNote("Spare key is under the green pot")
        say("remember privately that the spare key is under the green pot", item: "item_1", late: true)
        store.undoForgetNote("Spare key is under the green pot")
        store.end(a, at: clock.now)
        store.drain()
        XCTAssertFalse(text(file(for: a)).contains("green pot"))
        XCTAssertEqual(records(file(for: a)).first { $0["t"] == "aster" }?["private"], .bool(true))
    }

    func testMemoLinesAreWrittenAsMemoMarkers() {
        let a = begin()
        say("notes about the landlord meeting", memo: true)
        store.end(a, at: clock.now)
        store.drain()
        XCTAssertFalse(text(file(for: a)).contains("landlord"))
        XCTAssertEqual(records(file(for: a)).first { $0["t"] == "you" }?["memo"], .bool(true))
    }

    /// Critique C9: the sealed values are computed once per snapshot, never per record.
    func testSealedValuesAreComputedOncePerSnapshotNotPerRecord() {
        let note = MemoryRecord(id: UUID(), kind: .fact, text: "Bike lock code is Q7-Kestrel", subject: nil,
                                sealedSpans: [SealedSpan(start: 18, end: 28, rule: "S-code")], isPrivate: true, pinned: false,
                                personId: nil, place: nil, createdAt: clock.now, updatedAt: clock.now, dateUnknown: false,
                                timeZone: "UTC", expiresAt: nil, source: .voiceAsked, consentSurface: .lens, version: 1)
        store.updateSealedSources(JournalSealedSources(records: [note]))
        let a = begin()
        for i in 0..<50 { say("is it Q7-Kestrel? \(i)") }
        store.end(a, at: clock.now)
        store.drain()
        XCTAssertEqual(store.sealedComputations, 1)
        XCTAssertFalse(text(file(for: a)).contains("Kestrel"))
    }

    // MARK: Probe position (critique C16)

    func testJournalEventsAreFilteredBeforeAnything() {
        store.setProbePosition(run: "boot-fx000001", seq: 100)
        store.observe(ev: "journal_begin", run: "boot-fx999999", seq: 999, wall: "", data: [:])
        XCTAssertEqual(store.probePosition.run, "boot-fx000001")
        XCTAssertEqual(store.probePosition.seq, 100)
    }

    func testObserverStartsFromTheGivenRunAndKeepsTheMaxSeq() {
        store.setProbePosition(run: "boot-fx000001", seq: 100)
        store.observe(ev: "audio_levels", run: "boot-fx000001", seq: 90, wall: "", data: [:])
        XCTAssertEqual(store.probePosition.seq, 100, "a record from another thread may arrive out of order")
        store.observe(ev: "audio_levels", run: "boot-fx000001", seq: 120, wall: "", data: [:])
        XCTAssertEqual(store.probePosition.seq, 120)
        let a = begin()
        say("hello")
        store.end(a, at: clock.now)
        store.drain()
        XCTAssertEqual(records(file(for: a)).first { $0["t"] == "you" }?["pseq"], .int(120))
    }

    // MARK: s1025 r3 (re-check 3, should-fix): "Keep that private." in the journal

    private let rings = QuickSearchResult(answer: "Rings start at £900 at Halloway.", facts: ["Halloway Jewellers, Kirkgate"],
                                          unsure: false, sources: [], live: false, searched: true, model: "stub",
                                          serviceTier: nil, elapsedMs: 3_000)

    /// A search turn: its wearer line, the call, Aster's reply and (unless `late`) its result, then 90 s on (past the
    /// journal's 60 s window around a private line) whatever is said next.
    private func searchTurn(resultLate: Bool = false) {
        say("Find Halloway Jewellers engagement rings.", item: "item_1")
        store.tool(call("quick_search", "call_h", #"{"query":"Halloway Jewellers engagement rings"}"#, response: "resp_1"),
                   output: ["status": "started"], ms: 2, muted: false)
        store.aster("Checking Halloway now.", response: "resp_1", textOnly: false)
        if !resultLate { store.result(callId: "call_h", query: "Halloway Jewellers engagement rings", result: rings) }
        clock.advance(90)
    }

    /// The journal is the copy that leaves the phone. "Keep that private." after a search marked only its own 60 s window
    /// (and carried the mark to the next line), so the search's wearer line, its arguments and its result, and Aster's
    /// reply stayed in clear. The turn before such a request is now made private in place, and nothing is carried.
    func testKeepThatPrivateMakesTheTurnBeforeItPrivateInPlace() {
        for request in ["Keep that private.", "That's a secret.", "Keep the last search private, thanks."] {
            let a = begin()
            searchTurn()
            say(request, item: "item_2")
            say("What's the weather in Harrogate this weekend?", item: "item_3")
            store.tool(call("quick_search", "call_w", #"{"query":"Harrogate weather this weekend"}"#, response: "resp_3"),
                       output: ["status": "started"], ms: 2, muted: false)
            store.end(a, at: clock.now)
            store.drain()
            let body = text(file(for: a))
            for gone in ["Halloway", "£900", "Kirkgate", "Checking"] {
                XCTAssertFalse(body.contains(gone), "\(request): \(gone)")
            }
            XCTAssertTrue(body.contains("What's the weather in Harrogate this weekend?"), "\(request): never the next line")
            XCTAssertTrue(body.contains("Harrogate weather this weekend"), "\(request): the next search")
            let rows = records(file(for: a))
            XCTAssertEqual(rows.first { $0["t"] == "you" }?["private"], .bool(true), request)
            XCTAssertEqual(rows.first { $0["t"] == "tool" }?["private"], .bool(true), request)
            XCTAssertEqual(rows.first { $0["t"] == "result" }?["private"], .bool(true), request)
            XCTAssertEqual(rows.first { $0["t"] == "aster" }?["private"], .bool(true), request)
        }
    }

    /// The same with the bare name or a command between the search and the request, and with the search's result landing
    /// only after the request (it is private as it lands). A request with a fact of its own marks only itself.
    func testKeepThatPrivateAfterTheBareNameOrALateResultStillMeansTheSearch() {
        for between in ["Aster.", "Stop."] {
            let a = begin()
            searchTurn(resultLate: true)
            say(between, item: "item_n")
            say("Keep that private.", item: "item_2")
            store.result(callId: "call_h", query: "Halloway Jewellers engagement rings", result: rings)
            store.end(a, at: clock.now)
            store.drain()
            let body = text(file(for: a))
            for gone in ["Halloway", "£900", "Kirkgate"] { XCTAssertFalse(body.contains(gone), "\(between): \(gone)") }
        }
        let b = begin()
        searchTurn()
        say("Keep that private: the gate code is 4471.", item: "item_2")
        store.end(b, at: clock.now)
        store.drain()
        XCTAssertTrue(text(file(for: b)).contains("Find Halloway Jewellers engagement rings."), "a fact of its own")
    }

    // MARK: s1025 r3 fix-up (skeptic, must-fix): a camera look or a follow-up before the request

    /// A camera look is a turn of its own: "Keep that private." 90 s after it (past the 60 s window) makes the look and
    /// Aster's description private in place (756a432 skipped the look as a voice command and kept both in clear). A
    /// follow-up ("Tell me more.") goes with the turn before it: after a search both turns are private, and the
    /// follow-up's reply landing later (after the next line, past the window) is private as it lands; a follow-up that
    /// opens the conversation is the turn meant.
    func testKeepThatPrivateAfterALookOrAFollowUpMakesThatTurnPrivateInPlace() {
        for look in ["What's this?", "Is this mole normal? What am I looking at?"] {
            let a = begin()
            say(look, item: "item_1")
            store.aster("That looks like a flat brown mole beside a freckle.", response: "resp_1", textOnly: false)
            clock.advance(90)
            say("Keep that private.", item: "item_2")
            store.end(a, at: clock.now)
            store.drain()
            let body = text(file(for: a))
            for gone in ["mole", "freckle"] { XCTAssertFalse(body.contains(gone), "\(look): \(gone)") }
            XCTAssertEqual(records(file(for: a)).first { $0["t"] == "you" }?["private"], .bool(true), look)
        }
        let b = begin()
        searchTurn()
        observe("rt_server", seq: 1, ["type": "input_audio_buffer.speech_stopped", "item_id": "item_m"])
        observe("rt_server", seq: 2, ["type": "response.created", "response_id": "resp_m"])
        say("Tell me more.", item: "item_m")
        clock.advance(5)
        say("Keep that private.", item: "item_2")
        clock.advance(61)
        say("What's the weather in Harrogate this weekend?", item: "item_3")
        store.aster("Halloway's platinum range starts at £1,400.", response: "resp_m", textOnly: false)
        store.end(b, at: clock.now)
        store.drain()
        let body = text(file(for: b))
        for gone in ["Halloway", "£900", "Kirkgate", "1,400"] { XCTAssertFalse(body.contains(gone), "after a search: \(gone)") }
        XCTAssertTrue(body.contains("What's the weather in Harrogate this weekend?"), "never the next line")
        let c = begin()
        say("Tell me more.", item: "item_1")
        store.aster("Halloway's platinum range starts at £1,400.", response: "resp_1", textOnly: false)
        clock.advance(90)
        say("Keep that private.", item: "item_2")
        store.end(c, at: clock.now)
        store.drain()
        XCTAssertFalse(text(file(for: c)).contains("1,400"), "a follow-up first")
    }

    // MARK: s1025 r3 fix-up (skeptic, should-fix): counted requests and this whole conversation

    /// Three searches 90 s apart (past the 60 s window), each with Aster's reply.
    private func threeSearches() {
        for (n, s) in [("When does the Brannock Street bakery open?", "Brannock"),
                       ("Find Halloway Jewellers engagement rings.", "Halloway"),
                       ("How much is a room at the Corvane Hotel?", "Corvane")].enumerated() {
            say(s.0, item: "item_s\(n)")
            store.aster("Checking \(s.1) now.", response: "resp_s\(n)", textOnly: false)
            clock.advance(90)
        }
    }

    /// A counted request ("Keep the last two searches private.") makes that many turns private in place and never the
    /// next line; "Keep this conversation private." the whole file so far and every line after it (57a7a3a's grammar
    /// took neither as a request: the journal kept them all in clear).
    func testCountedAndWholeConversationRequestsInTheJournal() {
        let a = begin()
        threeSearches()
        say("Keep the last two searches private.", item: "item_r")
        clock.advance(90)
        say("What's the weather in Harrogate this weekend?", item: "item_h")
        store.end(a, at: clock.now)
        store.drain()
        let body = text(file(for: a))
        XCTAssertTrue(body.contains("Brannock"), "the search before the two")
        for gone in ["Halloway", "Corvane"] { XCTAssertFalse(body.contains(gone), "the last two: \(gone)") }
        XCTAssertTrue(body.contains("Harrogate"), "never the next line")
        let b = begin()
        threeSearches()
        say("Keep this conversation private.", item: "item_r")
        clock.advance(90)
        say("What's the weather in Harrogate this weekend?", item: "item_h")
        store.aster("Dry and mild in Harrogate.", response: "resp_h", textOnly: false)
        store.end(b, at: clock.now)
        store.drain()
        let whole = text(file(for: b))
        for gone in ["Brannock", "Halloway", "Corvane", "Harrogate"] { XCTAssertFalse(whole.contains(gone), "this conversation: \(gone)") }
        // A counted request that points on: the next two lines (the second past the request's own 60 s window, 50 s
        // after the first), never a third.
        let c = begin()
        say("Keep the next two questions private.", item: "item_r")
        clock.advance(30)
        say("When does the Brannock Street bakery open?", item: "item_1")
        clock.advance(50)
        say("Find Halloway Jewellers engagement rings.", item: "item_2")
        clock.advance(50)
        say("How much is a room at the Corvane Hotel?", item: "item_3")
        store.end(c, at: clock.now)
        store.drain()
        let next = text(file(for: c))
        for gone in ["Brannock", "Halloway"] { XCTAssertFalse(next.contains(gone), "the next two: \(gone)") }
        XCTAssertTrue(next.contains("Corvane"), "never a third")
    }

    // MARK: s1025 r3 fix-up (skeptic, nit): what a private or forgotten turn's records keep

    private let ringsWithSources = QuickSearchResult(answer: "Rings start at £900 at Halloway.", facts: ["Halloway Jewellers, Kirkgate"],
                                                     unsure: false,
                                                     sources: [QuickSource(id: "s1", title: "Halloway Jewellers | Engagement rings",
                                                                           url: "https://halloway-jewellers.example/rings",
                                                                           feed: nil)],
                                                     live: false, searched: true, model: "stub", serviceTier: nil,
                                                     elapsedMs: 3_000)

    /// A private turn's result kept each source's domain in clear ("halloway-jewellers.example" names the search), after
    /// "Keep that private." and in a "Privately, …" turn. The domain now reads [private] like the title. (A forgotten
    /// turn's keeps its domain, as ConversationJournalFormatTests pins: not changed here.)
    func testAPrivateTurnsResultKeepsNoSourceTitleOrDomain() {
        let a = begin()
        say("Find Halloway Jewellers engagement rings.", item: "item_1")
        store.tool(call("quick_search", "call_h", #"{"query":"Halloway Jewellers engagement rings"}"#, response: "resp_1"),
                   output: ["status": "started"], ms: 2, muted: false)
        store.result(callId: "call_h", query: "Halloway Jewellers engagement rings", result: ringsWithSources)
        clock.advance(90)
        say("Keep that private.", item: "item_2")
        store.end(a, at: clock.now)
        store.drain()
        let b = begin()
        observe("rt_server", seq: 1, ["type": "input_audio_buffer.speech_stopped", "item_id": "item_p"])
        observe("rt_server", seq: 2, ["type": "response.created", "response_id": "resp_p"])
        say("Privately, find Halloway Jewellers engagement rings.", item: "item_p")
        store.tool(call("quick_search", "call_p", #"{"query":"Halloway Jewellers engagement rings"}"#, response: "resp_p"),
                   output: ["status": "started"], ms: 2, muted: false)
        clock.advance(70)
        store.result(callId: "call_p", query: "Halloway Jewellers engagement rings", result: ringsWithSources)
        store.end(b, at: clock.now)
        store.drain()
        for (label, id) in [("keep that private", a), ("privately", b)] {
            let body = text(file(for: id))
            for gone in ["halloway-jewellers.example", "Halloway", "Engagement rings"] {
                XCTAssertFalse(body.contains(gone), "\(label): \(gone)")
            }
        }
    }

    /// Side talk between the search and "Keep that private." never becomes the turn meant (with it, only the side talk
    /// was private and the search stayed in clear).
    func testSideTalkBeforeKeepThatPrivateLeavesTheSearchTheTurnMeant() {
        let a = begin()
        searchTurn()
        store.wearer(JournalWearerLine(text: "Hang on, the bus is here.", item: "item_s", late: false, sideTalk: true,
                                       addressed: false, memo: false))
        say("Keep that private.", item: "item_2")
        store.end(a, at: clock.now)
        store.drain()
        let body = text(file(for: a))
        for gone in ["Halloway", "£900", "Kirkgate", "Checking"] { XCTAssertFalse(body.contains(gone), gone) }
    }

    /// A call or a dropped call that answers the private turn's item, written after the request (and after the next
    /// line, past the 60 s window), is private as it lands: the turn's item joins the private items.
    func testACallOfThePrivateTurnLandingAfterTheRequestIsPrivate() {
        let a = begin()
        observe("rt_server", seq: 1, ["type": "input_audio_buffer.speech_stopped", "item_id": "item_1"])
        observe("rt_server", seq: 2, ["type": "response.created", "response_id": "resp_1"])
        say("Find Halloway Jewellers engagement rings.", item: "item_1")
        clock.advance(90)
        say("Keep that private.", item: "item_2")
        clock.advance(61)
        say("What's the weather in Harrogate this weekend?", item: "item_3")
        store.tool(call("quick_search", "call_late", #"{"query":"Halloway Jewellers opening hours"}"#, response: "resp_1"),
                   output: ["status": "started"], ms: 2, muted: false)
        store.response(JournalResponse(id: "resp_1", status: "cancelled", reason: "turn_detected", origin: "voice",
                                       item: "item_1", answered: true, sideTalk: false, hadAudio: false,
                                       calls: [call("research", "call_drop", #"{"query":"Halloway Jewellers ring sizes"}"#,
                                                    response: "resp_1")], replyText: ""))
        store.end(a, at: clock.now)
        store.drain()
        let body = text(file(for: a))
        for gone in ["Halloway", "opening hours", "ring sizes"] { XCTAssertFalse(body.contains(gone), gone) }
        XCTAssertTrue(body.contains("Harrogate"), "the next line stays clear")
    }

    // MARK: s1025 r3 privacy unit (P2, the journal): the whole turn before "Keep that private." and its late lookups

    private let clinicQuestion = "Is the walk-in clinic on Harbour Road open on Sundays?"
    private let clinicQuery = "walk-in clinic Harbour Road Sunday opening hours"
    private let clinicCard = "10:00–16:00 · Harbour Road walk-in clinic"
    private let clinicReply = "It opens at ten on Sundays and shuts at four."
    private let clinicLink = JournalLink(title: "Harbour Road walk-in clinic | Opening times",
                                         url: "https://maps.example/place/harbour-road-walk-in-clinic")
    private let clinic = QuickSearchResult(answer: "The Harbour Road walk-in clinic opens 10:00–16:00 on Sundays.",
                                           facts: ["Harbour Road walk-in clinic, Sundays 10:00–16:00"], unsure: false,
                                           sources: [QuickSource(id: "s1", title: "Harbour Road walk-in clinic | Opening times",
                                                                 url: "https://maps.example/place/harbour-road-walk-in-clinic",
                                                                 feed: nil)],
                                           live: false, searched: true, model: "stub", serviceTier: nil, elapsedMs: 2_400)
    /// What must never stay in the file once the clinic turn is private.
    private let clinicWords = ["clinic", "Harbour", "harbour-road", "Sundays", "10:00", "Checking quickly", "ten on"]
    /// The next search's source is on the same site as the clinic's (a maps site): its link stays clear.
    private let bakeryLink = JournalLink(title: "Brannock Street Bakery", url: "https://maps.example/place/brannock-street-bakery")

    /// An open turn 90 s before the next one (past the 60 s window): the turn before the private one.
    private func weatherTurn() {
        say("What's the weather in Harrogate this weekend?", item: "item_w")
        store.aster("Dry and mild in Harrogate.", response: "resp_w", textOnly: false)
        clock.advance(90)
    }

    /// The clinic turn as the app writes it: the wearer's question, "Checking quickly.", the quick_search call and
    /// (unless `resultLate`) what its result brings; then 90 s on, past the 60 s window.
    private func clinicTurn(resultLate: Bool = false) {
        observe("rt_server", seq: 11, ["type": "input_audio_buffer.speech_stopped", "item_id": "item_c"])
        observe("rt_server", seq: 12, ["type": "response.created", "response_id": "resp_c"])
        say(clinicQuestion, item: "item_c")
        store.aster("Checking quickly.", response: "resp_c", textOnly: false)
        store.tool(call("quick_search", "call_c", #"{"query":"walk-in clinic Harbour Road Sunday opening hours"}"#,
                        response: "resp_c"), output: ["status": "started"], ms: 2, muted: false)
        if !resultLate { clinicDelivery() }
        clock.advance(90)
    }

    /// The search's result and what its delivery writes after it, as History records them (no call id): its source
    /// link, the result card, the quick check card, then Aster's reply (a response the phone created).
    private func clinicDelivery() {
        store.result(callId: "call_c", query: clinicQuery, result: clinic)
        store.sources([clinicLink])
        store.card(kind: "fact", summary: clinicCard, sent: true, at: clock.now)
        store.card(kind: "quick_check", summary: "Quick check: " + clinicQuery, sent: true, at: clock.now)
        store.aster(clinicReply, response: "resp_d", textOnly: false)
    }

    /// "Keep that private." after a walk-in clinic search, 90 s on: every record of that turn reads [private] in place
    /// (the wearer's question, "Checking quickly.", the call's arguments, the result's query, answer and facts, its source
    /// link's title and URL, both cards' summaries, Aster's reply), a line and a card with their original length, each
    /// with private: true. The turn before stays clear. The probe gets counts only, and why. A card of that result whose
    /// delivery was held for the floor and lands after the request is private too.
    func testKeepThatPrivateMakesEveryRecordOfTheTurnBeforeItPrivate() {
        let a = begin()
        weatherTurn()
        clinicTurn()
        say("Keep that private.", item: "item_k")
        store.card(kind: "fact", summary: "Sundays 10:00–16:00 · Harbour Road walk-in clinic", sent: false, at: clock.now)
        store.end(a, at: clock.now)
        store.drain()
        let body = text(file(for: a))
        for gone in clinicWords { XCTAssertFalse(body.contains(gone), gone) }
        let rows = records(file(for: a))
        XCTAssertEqual(rows.first { $0["t"] == "you" }?["text"], "What's the weather in Harrogate this weekend?", "the turn before")
        XCTAssertEqual(rows.first { $0["t"] == "aster" }?["text"], "Dry and mild in Harrogate.", "the turn before")
        XCTAssertEqual(rows.filter { $0["item"] == "item_w" || $0["response"] == "resp_w" }.compactMap { $0["private"] }, [])
        guard let start = rows.firstIndex(where: { $0["t"] == "you" && $0["item"] == "item_c" }),
              let end = rows.firstIndex(where: { $0["t"] == "you" && $0["item"] == "item_k" }) else { return XCTFail("the turn") }
        let turn = Array(rows[start..<end])
        XCTAssertEqual(turn.compactMap { $0["t"]?.stringValue }, ["you", "aster", "tool", "result", "sources", "card", "card", "aster"])
        for row in turn { XCTAssertEqual(row["private"], .bool(true), row["t"]?.stringValue ?? "?") }
        let token = JSONValue.string(JournalSchema.privateToken)
        XCTAssertEqual(turn.map { $0["text"] ?? $0["summary"] ?? .null }, [token, token, .null, .null, .null, token, token, token])
        XCTAssertEqual(turn.map { $0["len"] }, [.int(clinicQuestion.count), .int("Checking quickly.".count), nil, nil, nil,
                                                .int(clinicCard.count), .int(("Quick check: " + clinicQuery).count),
                                                .int(clinicReply.count)], "a line and a card keep their length")
        XCTAssertEqual(turn[2]["args"], ["query": token], "the call's arguments")
        XCTAssertEqual(turn[3]["query"], token)
        XCTAssertEqual(turn[3]["answer"], token)
        XCTAssertEqual(turn[3]["facts"], [token])
        XCTAssertEqual(turn[3]["sources"], [["title": token, "domain": token]])
        XCTAssertEqual(turn[4]["links"], [["title": token, "url": token]], "the source link's title and URL")
        XCTAssertEqual(rows.last { $0["t"] == "you" }?["private"], .bool(true), "the request itself asks for privacy")
        XCTAssertEqual(rows.last { $0["t"] == "card" }?["private"], .bool(true), "the held card, after the request")
        XCTAssertEqual(events.named("journal_privatised").last, ["records": .int(8), "why": "previous_turn"])
    }

    /// The search was still running at "Keep that private.": its result lands after the request, and so do the source
    /// link and the cards its delivery writes (History records them with no call id). Each is [private] as it lands, also
    /// the quick check card of a second, short search of that turn, whose words its result alone would not hold. The next
    /// search, its result, card and link stay clear.
    func testALateResultOfThatTurnAndWhatItsDeliveryWritesArePrivateAsTheyLand() {
        let physio = QuickSearchResult(answer: "Kelso Physio opens at 9.", facts: [], unsure: false, sources: [], live: false,
                                       searched: true, model: "stub", serviceTier: nil, elapsedMs: 1_500)
        let a = begin()
        weatherTurn()
        clinicTurn(resultLate: true)
        store.tool(call("quick_search", "call_k", #"{"query":"Kelso physio"}"#, response: "resp_c"),
                   output: ["status": "started"], ms: 2, muted: false)
        say("Keep that private.", item: "item_k")
        clinicDelivery()
        store.result(callId: "call_k", query: "Kelso physio", result: physio)
        store.card(kind: "quick_check", summary: "Quick check: Kelso physio", sent: false, at: clock.now)
        clock.advance(61)
        let bakery = QuickSearchResult(answer: "Brannock Street Bakery opens at 7:30.", facts: [], unsure: false,
                                       sources: [QuickSource(id: "s2", title: "Brannock Street Bakery",
                                                             url: "https://maps.example/place/brannock-street-bakery",
                                                             feed: nil)],
                                       live: false, searched: true, model: "stub", serviceTier: nil, elapsedMs: 2_000)
        say("When does the Brannock Street bakery open?", item: "item_b")
        store.tool(call("quick_search", "call_b", #"{"query":"Brannock Street bakery opening hours"}"#, response: "resp_b"),
                   output: ["status": "started"], ms: 2, muted: false)
        store.result(callId: "call_b", query: "Brannock Street bakery opening hours", result: bakery)
        store.sources([bakeryLink])
        store.card(kind: "quick_check", summary: "Quick check: Brannock Street bakery opening hours", sent: true, at: clock.now)
        store.end(a, at: clock.now)
        store.drain()
        let body = text(file(for: a))
        for gone in clinicWords + ["Kelso"] { XCTAssertFalse(body.contains(gone), gone) }
        for kept in ["When does the Brannock Street bakery open?", "Quick check: Brannock Street bakery opening hours",
                     bakeryLink.url, "opens at 7:30"] {
            XCTAssertTrue(body.contains(kept), "the next search stays clear: \(kept)")
        }
        let rows = records(file(for: a))
        XCTAssertEqual(rows.filter { $0["t"] == "result" }.map { $0["private"] == .bool(true) }, [true, true, false])
        XCTAssertEqual(rows.filter { $0["t"] == "sources" }.map { $0["private"] == .bool(true) }, [true, false])
        XCTAssertEqual(rows.filter { $0["t"] == "card" }.map { $0["private"] == .bool(true) }, [true, true, true, false])
        XCTAssertEqual(rows.filter { $0["t"] == "card" }.map { $0["len"] },
                       [.int(clinicCard.count), .int(("Quick check: " + clinicQuery).count),
                        .int("Quick check: Kelso physio".count), nil])
    }

    /// A question about privacy is no request: "How do I keep my profile private?" after the clinic search changes
    /// nothing in the file. "Keep this private." still works both ways: the turn before it and the line after it.
    func testAQuestionAboutPrivacyChangesNothingAndKeepThisPrivateWorksBothWays() {
        let a = begin()
        clinicTurn()
        say("How do I keep my profile private?", item: "item_q")
        store.end(a, at: clock.now)
        store.drain()
        XCTAssertFalse(records(file(for: a)).contains { $0["private"] == .bool(true) }, text(file(for: a)))
        for kept in [clinicQuestion, clinicQuery, clinicCard, clinicLink.url, clinicReply, "How do I keep my profile private?"] {
            XCTAssertTrue(text(file(for: a)).contains(kept), kept)
        }
        XCTAssertTrue(events.named("journal_privatised").isEmpty)
        let b = begin()
        clinicTurn()
        say("Keep this private.", item: "item_k")
        clock.advance(20)
        say("Book me the Friday slot at the Kelso physio.", item: "item_n")
        clock.advance(61)
        say("What's the weather in Harrogate this weekend?", item: "item_w")
        store.end(b, at: clock.now)
        store.drain()
        let body = text(file(for: b))
        for gone in clinicWords + ["Kelso", "Friday slot"] { XCTAssertFalse(body.contains(gone), gone) }
        XCTAssertTrue(body.contains("What's the weather in Harrogate this weekend?"), "only the line after it")
    }

    // MARK: Quality 25 Oct r3 follow-ups (the privacy check's should-fixes)

    /// Should-fix 0: a slow quick check is promoted to a longer look that runs as "promoted_" + its call id
    /// (`ToolRouter.promoteQuick`). Its result landed after "Keep that private." in clear, with its source link and both
    /// cards: the store never matched that id with the private turn's call. It is that call's result now, so it is
    /// [private] as it lands (the record keeps its own id), and it goes to the conversation that made the call: after
    /// "forget this conversation" it goes nowhere, where it landed in the next conversation's file.
    func testAPromotedLookOfThePrivateTurnIsPrivateAndGoesWithItsCall() {
        let a = begin()
        weatherTurn()
        clinicTurn(resultLate: true)
        say("Keep that private.", item: "item_k")
        store.result(callId: "promoted_call_c", query: clinicQuery, result: clinic)
        store.sources([clinicLink])
        store.card(kind: "fact", summary: clinicCard, sent: true, at: clock.now)
        store.card(kind: "quick_check", summary: "Quick check: " + clinicQuery, sent: true, at: clock.now)
        store.end(a, at: clock.now)
        store.drain()
        let body = text(file(for: a))
        for gone in clinicWords { XCTAssertFalse(body.contains(gone), gone) }
        let rows = records(file(for: a))
        XCTAssertEqual(rows.filter { $0["t"] == "result" }.map { $0["private"] == .bool(true) }, [true])
        XCTAssertEqual(rows.first { $0["t"] == "result" }?["call"], "promoted_call_c", "the record keeps its own id")
        XCTAssertEqual(rows.filter { $0["t"] == "sources" }.map { $0["private"] == .bool(true) }, [true])
        XCTAssertEqual(rows.filter { $0["t"] == "card" }.map { $0["private"] == .bool(true) }, [true, true])

        let flights = QuickSearchResult(answer: "Flights to Faro start at £89.", facts: [], unsure: false, sources: [],
                                        live: false, searched: true, model: "stub", serviceTier: nil, elapsedMs: 9_000)
        let c = begin()
        store.tool(call("quick_search", "call_f", #"{"query":"flights to Faro"}"#), output: ["status": "started"], ms: 2,
                   muted: false)
        store.delete([c])
        let d = begin(after: "forget_conversation")
        store.result(callId: "promoted_call_f", query: "flights to Faro", result: flights)
        observe("longer_result", seq: 40, ["call_id": "promoted_call_f", "ok": true, "ms": 9100])
        store.end(d, at: clock.now)
        store.drain()
        XCTAssertFalse(text(file(for: d)).contains("Faro"), "the forgotten conversation's promoted look is dropped")
        XCTAssertTrue(records(file(for: d)).filter { $0["t"] == "result" }.isEmpty)
        XCTAssertFalse(records(file(for: d)).contains { $0["t"] == "event" && $0["data"]?["call_id"] == "promoted_call_f" },
                       "and so is its event")
    }

    /// The response the phone created to deliver a result (its origin is phone: it answers no item), as the probe and
    /// the router report it: created, its origin, the calls it delivers (`ToolRouter.noteResponseCreated`).
    private func deliveryCreated(_ response: String, delivers calls: [String], seq: UInt64) {
        observe("rt_server", seq: seq, ["type": "response.created", "response_id": .string(response)])
        observe("tool_response_origin", seq: seq + 1, ["response_id": .string(response), "origin": "phone_quick_result"])
        store.delivers(response: response, calls: calls)
    }

    /// Should-fix 1: the response the phone creates to deliver a private turn's late result wrote its own records in
    /// clear (it answers no item): the model's show_card when no card reached the lens (`CardFallback.noCardLine`), a
    /// chained quick_search "for the rest" (`QuickMessage.continuationLine`) with that search's result and card, and,
    /// past the request's 60 s window, its reply. A response that delivers a private call is private now like one that
    /// answers a private item: its calls (their ids kept), so its chained search's result and card, and its reply; a
    /// call it drops too. Here the turn's quick check was promoted (its result and delivery name "promoted_call_c"); a
    /// "Privately, …" turn's delivery of a plain call is private too. The next search and its delivery stay clear.
    func testTheResponseThatDeliversAPrivateTurnsResultIsPrivateToo() {
        let parking = QuickSearchResult(answer: "The Harbour Road walk-in clinic car park is free after six.", facts: [],
                                        unsure: false, sources: [], live: false, searched: true, model: "stub",
                                        serviceTier: nil, elapsedMs: 1_800)
        let bakery = QuickSearchResult(answer: "Brannock Street Bakery opens at 7:30.", facts: [], unsure: false,
                                       sources: [], live: false, searched: true, model: "stub", serviceTier: nil,
                                       elapsedMs: 2_000)
        let a = begin()
        weatherTurn()
        clinicTurn(resultLate: true)
        say("Keep that private.", item: "item_k")
        clock.advance(61)
        say("When does the Brannock Street bakery open?", item: "item_b")
        store.tool(call("quick_search", "call_b", #"{"query":"Brannock Street bakery opening hours"}"#, response: "resp_b"),
                   output: ["status": "started"], ms: 2, muted: false)
        store.result(callId: "promoted_call_c", query: clinicQuery, result: clinic)   // the quick check was promoted
        deliveryCreated("resp_d", delivers: ["promoted_call_c"], seq: 21)
        store.tool(call("show_card", "call_s", #"{"kind":"fact","value":"10:00–16:00","label":"Harbour Road walk-in clinic"}"#,
                        response: "resp_d"), output: ["status": "shown"], ms: 2, muted: false)
        store.tool(call("quick_search", "call_p", #"{"query":"Harbour Road walk-in clinic parking"}"#, response: "resp_d"),
                   output: ["status": "started"], ms: 2, muted: false)
        store.aster(clinicReply, response: "resp_d", textOnly: false)
        var xray = call("research", "call_r", #"{"query":"Harbour Road walk-in clinic x-ray"}"#, response: "resp_d")
        xray.isComplete = false   // a call the response dropped (its item never completed)
        store.response(JournalResponse(id: "resp_d", status: "completed", reason: nil, origin: "phone", item: nil,
                                       answered: true, sideTalk: false, hadAudio: true, calls: [xray], replyText: ""))
        store.result(callId: "call_p", query: "Harbour Road walk-in clinic parking", result: parking)
        store.card(kind: "quick_check", summary: "Quick check: Harbour Road walk-in clinic parking", sent: true, at: clock.now)
        store.result(callId: "call_b", query: "Brannock Street bakery opening hours", result: bakery)
        deliveryCreated("resp_e", delivers: ["call_b"], seq: 31)
        store.tool(call("show_card", "call_t", #"{"kind":"fact","value":"7:30","label":"Brannock Street Bakery"}"#,
                        response: "resp_e"), output: ["status": "shown"], ms: 2, muted: false)
        store.aster("Brannock Street Bakery opens at half seven.", response: "resp_e", textOnly: false)
        store.end(a, at: clock.now)
        store.drain()
        let body = text(file(for: a))
        for gone in clinicWords + ["parking", "car park", "x-ray"] { XCTAssertFalse(body.contains(gone), gone) }
        let rows = records(file(for: a))
        let tools = rows.filter { $0["t"] == "tool" || $0["t"] == "call" }
        XCTAssertEqual(tools.map { $0["call"]?.stringValue ?? "?" }, ["call_c", "call_b", "call_s", "call_p", "call_r", "call_t"])
        XCTAssertEqual(tools.map { $0["private"] == .bool(true) }, [true, false, true, true, true, false],
                       "the delivery's own calls, its dropped one too; never the next search's")
        XCTAssertEqual(rows.filter { $0["t"] == "result" }.map { $0["private"] == .bool(true) }, [true, true, false],
                       "the chained search's result as it lands")
        XCTAssertEqual(rows.filter { $0["t"] == "card" }.map { $0["private"] == .bool(true) }, [true])
        let replies = rows.filter { $0["t"] == "aster" && ($0["response"] == "resp_d" || $0["response"] == "resp_e") }
        XCTAssertEqual(replies.map { $0["private"] == .bool(true) }, [true, false], "its reply, past the 60 s window")
        XCTAssertEqual(replies.first?["len"], .int(clinicReply.count))
        for kept in ["When does the Brannock Street bakery open?", "Brannock Street bakery opening hours", "opens at 7:30",
                     "Brannock Street Bakery opens at half seven."] {
            XCTAssertTrue(body.contains(kept), "the next search and its delivery stay clear: \(kept)")
        }

        let b = begin()
        observe("rt_server", seq: 41, ["type": "input_audio_buffer.speech_stopped", "item_id": "item_p"])
        observe("rt_server", seq: 42, ["type": "response.created", "response_id": "resp_p"])
        say("Privately, is the walk-in clinic on Harbour Road open on Sundays?", item: "item_p")
        store.tool(call("quick_search", "call_q", #"{"query":"walk-in clinic Harbour Road Sunday opening hours"}"#,
                        response: "resp_p"), output: ["status": "started"], ms: 2, muted: false)
        clock.advance(70)
        say("What's the weather in Harrogate this weekend?", item: "item_w2")
        store.result(callId: "call_q", query: clinicQuery, result: clinic)
        deliveryCreated("resp_q", delivers: ["call_q"], seq: 43)
        store.tool(call("show_card", "call_u", #"{"kind":"fact","value":"10:00–16:00","label":"Harbour Road walk-in clinic"}"#,
                        response: "resp_q"), output: ["status": "shown"], ms: 2, muted: false)
        // Its transcript never came: the reply so far, written at its response.done.
        store.response(JournalResponse(id: "resp_q", status: "cancelled", reason: "turn_detected", origin: "phone", item: nil,
                                       answered: true, sideTalk: false, hadAudio: true, calls: [], replyText: clinicReply))
        store.end(b, at: clock.now)
        store.drain()
        let privately = text(file(for: b))
        for gone in clinicWords { XCTAssertFalse(privately.contains(gone), "privately: \(gone)") }
        XCTAssertTrue(privately.contains("What's the weather in Harrogate this weekend?"), "privately: the next line")
        let partial = records(file(for: b)).first { $0["t"] == "aster" && $0["response"] == "resp_q" }
        XCTAssertEqual(partial?["partial"], .bool(true), "privately: the reply so far")
        XCTAssertEqual(partial?["private"], .bool(true), "privately: the reply so far")
    }

    /// Nit 4 (two of the check's surviving mutations): a result that landed before "Keep that private." is made private
    /// in place, and its source link, held for the floor and written after the request, is private by the result's
    /// source titles, read from the record before it was made private (`JournalPrivateResult(record:)`); the probe says
    /// why, "previous_turn", and "conversation" for "Keep this conversation private.".
    func testAHeldLinkOfAResultMadePrivateInPlaceIsPrivateAndTheProbeSaysWhy() {
        let a = begin()
        weatherTurn()
        observe("rt_server", seq: 11, ["type": "input_audio_buffer.speech_stopped", "item_id": "item_c"])
        observe("rt_server", seq: 12, ["type": "response.created", "response_id": "resp_c"])
        say(clinicQuestion, item: "item_c")
        store.tool(call("quick_search", "call_c", #"{"query":"walk-in clinic Harbour Road Sunday opening hours"}"#,
                        response: "resp_c"), output: ["status": "started"], ms: 2, muted: false)
        store.result(callId: "call_c", query: clinicQuery, result: clinic)
        clock.advance(20)
        say("Keep that private.", item: "item_k")
        store.sources([clinicLink])
        store.end(a, at: clock.now)
        store.drain()
        XCTAssertEqual(records(file(for: a)).filter { $0["t"] == "sources" }.map { $0["private"] == .bool(true) }, [true],
                       "the held link")
        XCTAssertFalse(text(file(for: a)).contains("harbour-road"))
        XCTAssertEqual(events.named("journal_privatised").last?["why"], "previous_turn")
        let b = begin()
        weatherTurn()
        clinicTurn()
        say("Keep this conversation private.", item: "item_k")
        store.end(b, at: clock.now)
        store.drain()
        XCTAssertEqual(events.named("journal_privatised").last?["why"], "conversation")
    }

    // MARK: Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 2): a private line after its own call

    /// A private wearer line whose transcript lands after its own search's call was written (the app writes a call at its
    /// response's done; the transcript can land later, and later still once the next turn began): "Privately, …", the
    /// line "Keep the next thing private." carries, and a late transcript whose result was in too. The privatiser rewrote
    /// only memory calls and Aster's lines in the 60 s window, so the quick_search record stayed in clear, its call never
    /// joined the private calls, and its result (query, answer, facts, source titles and domains), its source link and
    /// its card stayed in clear in the file (the check's probes J1, J2). Now the records of the responses that answer the
    /// line's item (their calls, and a result of them already written) are private in place, their calls are kept, and
    /// what lands later is private as it lands. The next search stays clear. Counts only, with why.
    func testAPrivateLineAfterItsOwnSearchsCallMakesTheCallAndWhatItFindsPrivate() {
        let bakery = QuickSearchResult(answer: "Brannock Street Bakery opens at 7:30.", facts: [], unsure: false,
                                       sources: [QuickSource(id: "s1", title: "Brannock Street Bakery",
                                                             url: "https://maps.example/place/brannock-street-bakery",
                                                             feed: nil)],
                                       live: false, searched: true, model: "stub", serviceTier: nil, elapsedMs: 2_000)
        let rings = "Halloway Jewellers engagement rings"
        func privatised() -> Int { events.named("journal_privatised").filter { $0["why"] == "private_line" }.count }
        for shape in ["privately", "forward", "late"] {
            let before = privatised()
            let a = begin()
            if shape == "forward" {
                say("Keep the next thing private.", item: "item_k")
                clock.advance(4)
            }
            observe("rt_server", seq: 1, ["type": "input_audio_buffer.speech_stopped", "item_id": "item_p"])
            observe("rt_server", seq: 2, ["type": "response.created", "response_id": "resp_p"])
            store.tool(call("quick_search", "call_p", #"{"query":"\#(rings)"}"#, response: "resp_p"),
                       output: ["status": "started"], ms: 2, muted: false)
            if shape == "late" {
                // Its result is in, and the next turn began, before the transcript lands.
                store.result(callId: "call_p", query: rings, result: ringsWithSources)
                observe("rt_server", seq: 3, ["type": "input_audio_buffer.speech_stopped", "item_id": "item_n"])
            }
            say(shape == "forward" ? "Find \(rings)." : "Privately, find \(rings).", item: "item_p", late: shape == "late")
            clock.advance(5)
            if shape != "late" { store.result(callId: "call_p", query: rings, result: ringsWithSources) }
            store.sources([JournalLink(title: "Halloway Jewellers | Engagement rings", url: "https://halloway-jewellers.example/rings")])
            store.card(kind: "quick_check", summary: "Quick check: " + rings, sent: true, at: clock.now)
            clock.advance(90)
            observe("rt_server", seq: 4, ["type": "input_audio_buffer.speech_stopped", "item_id": "item_b"])
            observe("rt_server", seq: 5, ["type": "response.created", "response_id": "resp_b"])
            say("When does the Brannock Street bakery open?", item: "item_b")
            store.tool(call("quick_search", "call_b", #"{"query":"Brannock Street bakery opening hours"}"#, response: "resp_b"),
                       output: ["status": "started"], ms: 2, muted: false)
            store.result(callId: "call_b", query: "Brannock Street bakery opening hours", result: bakery)
            store.sources([bakeryLink])
            store.end(a, at: clock.now)
            store.drain()
            let body = text(file(for: a))
            for gone in ["Halloway", "halloway-jewellers.example", "£900", "Kirkgate"] {
                XCTAssertFalse(body.contains(gone), "\(shape): \(gone) in the file")
            }
            let rows = records(file(for: a))
            XCTAssertEqual(rows.first { $0["t"] == "tool" && $0["call"] == "call_p" }?["private"], .bool(true), "\(shape): the call")
            XCTAssertEqual(rows.first { $0["t"] == "result" && $0["call"] == "call_p" }?["private"], .bool(true),
                           "\(shape): its result")
            XCTAssertEqual(rows.filter { $0["t"] == "sources" }.map { $0["private"] == .bool(true) }, [true, false],
                           "\(shape): its link, and the next search's in clear")
            XCTAssertEqual(rows.filter { $0["t"] == "card" }.map { $0["private"] == .bool(true) }, [true], "\(shape): its card")
            for kept in ["Brannock Street bakery opening hours", "opens at 7:30", "brannock-street-bakery"] {
                XCTAssertTrue(body.contains(kept), "\(shape): the next search stays clear: \(kept)")
            }
            XCTAssertEqual(privatised() - before, 1, "\(shape): logged once, why private_line")
        }
    }
}
