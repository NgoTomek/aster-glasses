// Build A voice memos end to end (docs/BUILD_A_PLAN.md §5 package M acceptance): a fake memo
// transport + the REAL vault (MemoryVault, SQLite store in a temp dir, MemoryCrypto) + the REAL
// conversation engine: segments -> transcript (with a gap) -> summary -> saved encrypted -> recall
// finds it (kind memo, memo card) -> survives a lock / unlock -> backup and restore on a second
// phone -> delete. Synthetic text only; nothing here is a glasses or HFP measurement.

import XCTest

/// aster-api's memo routes, in memory.
final class FakeMemoTransport: MemoTransport, @unchecked Sendable {
    var segmentTexts: [Int: String] = [:]
    /// seq -> errors to throw before answering (each attempt consumes one).
    var segmentErrors: [Int: [MemoTransportError]] = [:]
    var summary = MemoSummaryResult(title: "Kitchen plans", summary: "Agreed the new worktop and the fitter's date.",
                                    todos: ["Call the fitter", "Order the worktop"])
    var summaryError: MemoTransportError?
    private(set) var segmentCalls: [Int] = []
    private(set) var summaryTranscripts: [String] = []
    private let lock = NSLock()

    func memoSegment(seq: Int, audio: Data, contentType: String) async throws -> MemoSegmentResult {
        let error: MemoTransportError? = lock.withLock {
            segmentCalls.append(seq)
            guard var errs = segmentErrors[seq], !errs.isEmpty else { return nil }
            let e = errs.removeFirst()
            segmentErrors[seq] = errs
            return e
        }
        if let error { throw error }
        return MemoSegmentResult(text: lock.withLock { segmentTexts[seq] } ?? "", seq: seq)
    }

    func memoSummary(transcript: String, timezone: String) async throws -> MemoSummaryResult {
        lock.withLock { summaryTranscripts.append(transcript) }
        if let summaryError { throw summaryError }
        return summary
    }
}

@MainActor
final class MemoEndToEndTests: XCTestCase {
    private var suites: [String] = []
    private var dirs: [URL] = []
    private let clock = MemoryTestClock()
    private var logs: [(String, [String: JSONValue])] = []

    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/London")!
        return c
    }

    override func tearDown() async throws {
        for s in suites { UserDefaults().removePersistentDomain(forName: s) }
        for d in dirs { try? FileManager.default.removeItem(at: d) }
    }

    private func newDefaults() -> UserDefaults {
        let name = "memo-e2e-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    private func sqlite() -> MemorySQLiteStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("memo-e2e-\(UUID().uuidString)", isDirectory: true)
        dirs.append(dir)
        return MemorySQLiteStore(directory: dir)
    }

    private func makeVault(keys: FakeMemoryKeys, store: MemoryBlobStore, server: FakeMemoryServer?) -> MemoryVault {
        let vault = MemoryVault()
        let clock = self.clock
        vault.configure(MemoryVault.Dependencies(keys: keys, store: store, backup: server, workspaceBinding: "ws-memo",
                                                 defaults: newDefaults(), calendar: calendar, now: { clock.now }))
        return vault
    }

    private func session(_ transport: FakeMemoTransport) -> MemoSession {
        let s = MemoSession(transport: transport, createdAt: clock.now, clock: { 0 }, log: { [weak self] e, d in
            self?.logs.append((e, d))
        })
        s.retryDelaySeconds = 0
        return s
    }

    private func audio(_ n: Int) -> Data { Data(repeating: UInt8(n & 0xFF), count: 1000 + n) }

    /// The skeptic's nit: a memo still being transcribed or summarised when Forget everything's wipe lands is not saved into
    /// the vault that follows: its words were spoken before he forgot everything. MemoController takes the fence when the
    /// memo starts and finishes the memo into it (pinned in ForgetEverythingWiringTests). A memo started after the wipe
    /// saves as before.
    func testAMemoStartedBeforeTheWipeIsNotSavedIntoTheVaultThatFollows() async throws {
        let vault = makeVault(keys: FakeMemoryKeys(), store: FakeMemoryStore(), server: nil)
        await vault.unlock()
        XCTAssertEqual(vault.state, .ready)
        let fence = MemoWipeFence(vault: vault)   // MemoController.start
        let transport = FakeMemoTransport()
        transport.segmentTexts = [0: "Physio said heel raises, three sets a day.", 1: "Book the next appointment."]
        let memo = session(transport)
        memo.submit(audio: audio(0), contentType: "audio/mp4")

        // Forget everything lands while the memo is still on its way (recorded, not yet transcribed and summarised).
        XCTAssertTrue(vault.beginForgetEverything())
        try await vault.forgetEverything()
        XCTAssertEqual(vault.state, .ready, "precondition: the vault that follows is ready to save")
        let outcome = await memo.finish(durationSeconds: 30, levels: nil, timezone: "Europe/London", sink: fence)
        XCTAssertEqual(outcome, .failed(code: MemoWipeFence.forgottenCode), "not saved")
        XCTAssertTrue(vault.memos.isEmpty, "nothing of it in the vault that follows")
        XCTAssertTrue(logs.contains { $0.0 == "memo_refused" && $0.1["reason"]?.stringValue == MemoWipeFence.forgottenCode })

        // A memo started after the wipe saves.
        let next = session(transport)
        next.submit(audio: audio(1), contentType: "audio/mp4")
        let saved = await next.finish(durationSeconds: 20, levels: nil, timezone: "Europe/London", sink: MemoWipeFence(vault: vault))
        guard case .saved = saved else { return XCTFail("not saved: \(saved)") }
        XCTAssertEqual(vault.memos.count, 1)
    }

    /// Wipe fixes (fix-up, the skeptic's should-fix): a memo he asks for INSIDE Forget everything's 30 s Undo window. Every
    /// word of it would be spoken after he tapped, yet the fence taken then holds the wipe generation from before that
    /// window's own wipe, so a memo still on its way when the window ended was refused ("Memo not saved · Forget everything
    /// ran") and lost; the vault refuses any save inside the window too. Saved, or never started: it is never started, before
    /// anything is recorded, with its own honest refusal (MemoPolicyTests). Once the window ends, by Undo or by its wipe, a
    /// memo starts and saves as before. Through the start's own vault inputs (`MemoPolicy.startRefusal(…, vault:)`, as
    /// MemoController.start reads them; pinned in ForgetEverythingWiringTests), every other fact holding.
    func testAMemoAskedForInsideTheUndoWindowIsSavedOrNeverStarted() async throws {
        let vault = makeVault(keys: FakeMemoryKeys(), store: FakeMemoryStore(), server: nil)
        await vault.unlock()
        func refusal() -> MemoPolicy.StartRefusal? {
            MemoPolicy.startRefusal(enabled: true, phase: .idle, sessionLive: true, glassesHFP: true, speechPath: true,
                                    paired: true, vault: vault, transport: true)
        }
        let transport = FakeMemoTransport()
        transport.segmentTexts = [0: "Zorblax: call the plumber about the boiler on Friday."]
        func record() async -> MemoSession.Outcome {
            let fence = MemoWipeFence(vault: vault)   // MemoController.start
            let memo = session(transport)
            memo.submit(audio: audio(0), contentType: "audio/mp4")
            return await memo.finish(durationSeconds: 30, levels: nil, timezone: "Europe/London", sink: fence)
        }
        XCTAssertNil(refusal(), "precondition: a memo may start")

        XCTAssertTrue(vault.beginForgetEverything())
        XCTAssertEqual(vault.state, .ready, "precondition: inside the window the vault is ready")
        XCTAssertFalse(vault.readOnly, "and writable")
        if refusal() == nil {
            // It started inside the window: every word of it is spoken after he tapped, so it must be saved.
            let fence = MemoWipeFence(vault: vault)   // MemoController.start
            let memo = session(transport)
            memo.submit(audio: audio(0), contentType: "audio/mp4")
            try await vault.forgetEverything()        // the window ends while the memo is still on its way
            let outcome = await memo.finish(durationSeconds: 40, levels: nil, timezone: "Europe/London", sink: fence)
            guard case .saved = outcome else { return XCTFail("a memo spoken after he tapped Forget everything was lost: \(outcome)") }
            XCTAssertEqual(vault.memos.count, 1)
            return
        }
        XCTAssertEqual(refusal(), .forgetEverythingPending, "never started: nothing is recorded")

        // Undo: a memo starts again and saves into the memory that came back.
        XCTAssertTrue(vault.undoForgetEverything())
        XCTAssertNil(refusal(), "after Undo a memo may start")
        guard case .saved = await record() else { return XCTFail("a memo after Undo is saved") }
        XCTAssertEqual(vault.memos.count, 1)

        // Forget everything again, to the end of its window: refused inside it; after the wipe a memo starts and saves.
        XCTAssertTrue(vault.beginForgetEverything())
        XCTAssertEqual(refusal(), .forgetEverythingPending)
        try await vault.forgetEverything()
        XCTAssertNil(refusal(), "after the wipe a memo may start")
        guard case .saved = await record() else { return XCTFail("a memo after the wipe is saved") }
        XCTAssertEqual(vault.memos.count, 1, "the one after the wipe (the one before it went with the wipe)")
    }

    func testRecordTranscribeSummariseSaveRecallRestoreDelete() async throws {
        let server = FakeMemoryServer()
        let keys = FakeMemoryKeys()
        let store = sqlite()
        let vault = makeVault(keys: keys, store: store, server: server)
        await vault.unlock()
        XCTAssertEqual(vault.state, .ready)
        // The notes moved to the phone (no notes), backup on: memos are pushed like notes.
        try await vault.runMigration(MemoryMigrationPlan(), backup: .iCloudKeychain)

        // 1. Three 60 s segments; the second fails twice (one retry) and leaves a gap; a long third
        //    segment makes the transcript span several vault rows.
        let transport = FakeMemoTransport()
        let long = String(repeating: "The fitter said the worktop needs two weeks. ", count: 300)
        transport.segmentTexts = [0: "Kitchen meeting with Sam about the worktop.", 2: long + "Aster, stop recording."]
        transport.segmentErrors = [1: [MemoTransportError(code: "upstream_error", retryable: true),
                                       MemoTransportError(code: "upstream_error", retryable: true)]]
        let memoSession = session(transport)
        for seq in 0..<3 { memoSession.submit(audio: audio(seq), contentType: "audio/mp4") }
        let levels = MemoLevelStats(windows: 170, p10: -70, p50: -25, p90: -12, voicedMedian: -14, quietSpeechShare: 0.12)
        let outcome = await memoSession.finish(durationSeconds: 170, levels: levels, timezone: "Europe/London", sink: vault)
        guard case .saved(let saved) = outcome else { return XCTFail("not saved: \(outcome)") }
        XCTAssertEqual(transport.segmentCalls.filter { $0 == 1 }.count, 2, "one retry, no more")
        XCTAssertTrue(saved.transcript.hasPrefix("Kitchen meeting with Sam about the worktop. [gap] The fitter"))
        XCTAssertFalse(saved.transcript.contains("stop recording"), "the voice stop phrase is not content")
        XCTAssertEqual(saved.title, "Kitchen plans")
        XCTAssertEqual(saved.todos, ["Call the fitter", "Order the worktop"])
        XCTAssertEqual(transport.summaryTranscripts.first, saved.transcript)
        XCTAssertTrue(logs.contains { $0.0 == "memo_segment" && $0.1["ok"]?.boolValue == false && $0.1["seq"]?.intValue == 1 })
        for (event, data) in logs {
            let encoded = JSONValue.object(data).encodedString()
            XCTAssertFalse(encoded.contains("fitter") || encoded.contains("Kitchen"), "\(event) logs no memo text")
        }

        // 2. Stored encrypted in the vault, split over rows that fit the 8 KB blob.
        XCTAssertEqual(vault.memos.count, 1)
        XCTAssertEqual(vault.memos.first, saved)
        let rows = try store.allRows()
        XCTAssertGreaterThan(rows.filter { $0.id != MemoryVaultMeta.rowId }.count, 3, "a head row + several transcript rows")
        for row in rows {
            XCTAssertLessThanOrEqual(row.blob.count + 16, MemoryLimits.backupBlobBytes)
            XCTAssertNil(String(data: row.blob, encoding: .utf8).flatMap { $0.contains("fitter") ? $0 : nil }, "ciphertext only")
        }

        // 3. Recall through the real conversation engine: kind memo, when, to-dos, a memo card.
        let host = FakeMemoryHost()
        host.memoryDate = clock.now.addingTimeInterval(600)
        let engine = MemoryConversation(vault: vault)
        engine.host = host
        host.say("what were my to-dos from that memo?")
        let recalled = await engine.recall(arguments: JSONValue.object(["query": "what were my to-dos from that memo"]).encodedString())
        let item = recalled["items"]?.arrayValue?.first
        XCTAssertEqual(item?["kind"]?.stringValue, "memo", "\(recalled)")
        XCTAssertEqual(item?["todos"]?.arrayValue?.count, 2)
        XCTAssertTrue(item?["when"]?.stringValue?.hasPrefix("today") == true)
        XCTAssertEqual(recalled["shown"]?.boolValue, true)
        guard case .list(_, _, let todoItems)? = host.cards.last?.content else { return XCTFail("no to-do card") }
        XCTAssertEqual(todoItems, ["Call the fitter", "Order the worktop"])
        // A keyword only the transcript holds.
        let keyword = await engine.recall(arguments: JSONValue.object(["query": "the memo where the fitter mentioned weeks"]).encodedString())
        XCTAssertEqual(keyword["items"]?.arrayValue?.first?["kind"]?.stringValue, "memo")
        XCTAssertTrue(keyword["items"]?.arrayValue?.first?["excerpt"]?.stringValue?.contains("weeks") == true)

        // 4. A lock / unlock reads the memo back from disk.
        vault.lockDown()
        XCTAssertTrue(vault.memos.isEmpty, "plaintext leaves RAM with Memory off")
        await vault.unlock()
        XCTAssertEqual(vault.memos.first, saved)

        // 5. Backup -> restore on a second phone (the iCloud Keychain copy of the key).
        await vault.sync()
        XCTAssertGreaterThanOrEqual(server.docs.count, rows.count - 1, "every memo row is backed up (meta stays)")
        let keys2 = FakeMemoryKeys()
        keys2.synced = keys.synced
        let phone2 = makeVault(keys: keys2, store: sqlite(), server: server)
        await phone2.unlock()
        _ = try await phone2.restoreFromBackup(recoveryKey: nil)
        XCTAssertEqual(phone2.memos.first?.transcript, saved.transcript)
        XCTAssertEqual(phone2.memos.first?.todos, saved.todos)

        // 6. Delete removes the head and every transcript row, and tombstones the backup docs.
        try vault.deleteMemo(id: saved.id)
        XCTAssertTrue(vault.memos.isEmpty)
        XCTAssertTrue(try store.allRows().allSatisfy { $0.id == MemoryVaultMeta.rowId }, "no memo row is left")
        await vault.sync()
        XCTAssertTrue(server.docs.values.allSatisfy { $0.deletedAt != nil })
        XCTAssertThrowsError(try vault.deleteMemo(id: saved.id))
    }

    func testFailedSummaryStillSavesTheTranscript() async throws {
        let vault = makeVault(keys: FakeMemoryKeys(), store: sqlite(), server: nil)
        await vault.unlock()
        let transport = FakeMemoTransport()
        transport.segmentTexts = [0: "Remember to renew the parking permit before Friday."]
        transport.summaryError = MemoTransportError(code: "upstream_error", retryable: true)
        let s = session(transport)
        s.submit(audio: audio(0), contentType: "audio/mp4")
        let outcome = await s.finish(durationSeconds: 20, levels: nil, timezone: "Europe/London", sink: vault)
        guard case .saved(let memo) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(transport.summaryTranscripts.count, 2, "one retry")
        XCTAssertEqual(memo.title, "Remember to renew the parking permit")
        XCTAssertEqual(memo.summary, "")
        XCTAssertEqual(vault.memos.count, 1)
    }

    func testNothingTranscribedIsNotSaved() async throws {
        let vault = makeVault(keys: FakeMemoryKeys(), store: sqlite(), server: nil)
        await vault.unlock()
        let transport = FakeMemoTransport()
        transport.segmentErrors = [0: [MemoTransportError(code: "invalid_audio", retryable: false)]]
        let s = session(transport)
        s.submit(audio: audio(0), contentType: "audio/mp4")
        let outcome = await s.finish(durationSeconds: 30, levels: nil, timezone: "UTC", sink: vault)
        XCTAssertEqual(outcome, .failed(code: "transcribe_failed"))
        XCTAssertEqual(transport.segmentCalls, [0], "a non-transient error is not retried")
        XCTAssertTrue(vault.memos.isEmpty)
        let empty = await session(transport).finish(durationSeconds: 3, levels: nil, timezone: "UTC", sink: vault)
        XCTAssertEqual(empty, .failed(code: "no_audio"))
    }

    func testSaveNeedsAnOpenWritableVault() async throws {
        let vault = makeVault(keys: FakeMemoryKeys(), store: sqlite(), server: nil)
        let memo = VoiceMemo(id: UUID().uuidString, createdAt: clock.now, durationSeconds: 5, title: "t", summary: "",
                             todos: [], transcript: "x", levels: nil)
        XCTAssertThrowsError(try vault.saveMemo(memo), "locked / off vault refuses")
        await vault.unlock()
        let bad = VoiceMemo(id: "not-a-uuid", createdAt: clock.now, durationSeconds: 5, title: "t", summary: "", todos: [],
                        transcript: "x", levels: nil)
        XCTAssertThrowsError(try vault.saveMemo(bad))
        XCTAssertNoThrow(try vault.saveMemo(memo))
        // Replacing by id keeps one memo and drops the old transcript rows.
        var edited = memo
        edited.title = "t2"
        edited.transcript = "y"
        try vault.saveMemo(edited)
        XCTAssertEqual(vault.memos.map(\.title), ["t2"])
        XCTAssertEqual(vault.memos.first?.transcript, "y")
        // Forget everything removes memos too.
        _ = vault.beginForgetEverything()
        XCTAssertTrue(vault.memos.isEmpty, "hidden inside the Undo window")
        vault.undoForgetEverything()
        XCTAssertEqual(vault.memos.count, 1)
        try await vault.forgetEverything()
        XCTAssertTrue(vault.memos.isEmpty)
    }
}
