// Wipe fixes (26 Oct), the skeptic's must-fix: Settings › Memory › Forget everything with "Also delete History" on, and the
// app dies inside the 30 s Undo window (jetsammed while suspended, or swiped away). The vault finishes its memory wipe at
// the next unlock (its own flag), but the rest of what he asked for lived only in RAM (MemoryForgetAllController's
// `pending.alsoHistory` and the window's commit closure), so History, the conversation journal and the saved answers on
// Aster's server stayed, and nothing said so. Through the REAL MemoryForgetAllController (a new one for each run of the app,
// on the same UserDefaults), MemoryVault, HistoryStore (its file in a temporary folder, read again by the next run) and
// ClipStore (its AsterAPI on a stub server). The app's launch calls `resumeUnfinished` (pinned in
// ForgetEverythingWiringTests). Synthetic words only. Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class ForgetAllInterruptedHostTests: XCTestCase {
    private let baseURL = URL(string: "https://stub.aster.invalid/")!
    private var dir: URL!
    private var suites: [String] = []

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("forget-all-\(UUID().uuidString)", isDirectory: true)
        ForgetAllClipServer.shared.reset()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        ForgetAllClipServer.shared.reset()
    }

    // MARK: Helpers

    private func makeDefaults() throws -> UserDefaults {
        let suite = "forget-all-\(UUID().uuidString)"
        suites.append(suite)
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func probeLog() -> ProbeLog { ProbeLog(directory: dir.appendingPathComponent("probe", isDirectory: true)) }

    /// History as the app keeps it (History/history.json), in the test folder. A new store on the folder is the next
    /// launch reading the file.
    private func makeHistory() -> HistoryStore {
        HistoryStore(directory: dir.appendingPathComponent("History", isDirectory: true), retention: .all)
    }

    /// One more conversation in History, on disk.
    private func talk(_ history: HistoryStore, _ line: String) {
        history.begin()
        history.append(.you, line, addressed: true)
        history.end()
        history.saveNow()
    }

    /// The saved answers on Aster's server, through ClipStore's own AsterAPI calls (the stub server answers).
    private func makeClips() -> ClipStore {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ForgetAllClipProtocol.self]
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: baseURL.absoluteString)
        return ClipStore(api: AsterAPI(baseURL: baseURL, testDevice: device, session: URLSession(configuration: config),
                                       log: probeLog()))
    }

    private func makeVault(keys: ForgetAllKeys, store: ForgetAllStore, defaults: UserDefaults) -> MemoryVault {
        let vault = MemoryVault()
        vault.configure(MemoryVault.Dependencies(keys: keys, store: store, backup: nil, workspaceBinding: "ws", defaults: defaults))
        return vault
    }

    // MARK: Tests

    /// The skeptic's reproduction, fixed: the window opens with "Also delete History" on, the app dies inside it (its
    /// commit never runs), and the next launch finishes what he asked for: the vault at its unlock, then History (and with
    /// it the journal) and every saved answer from before. The Memory screen says so.
    func testAnAppDeathInsideTheWindowStillDeletesHistoryAndTheSavedAnswers() async throws {
        let defaults = try makeDefaults()
        let keys = ForgetAllKeys()
        let store = ForgetAllStore()
        let before = makeHistory()
        talk(before, "What is my gym locker number?")
        XCTAssertEqual(before.conversations.count, 1)
        ForgetAllClipServer.shared.add("clip_1", savedAt: Date().addingTimeInterval(-3_600))
        ForgetAllClipServer.shared.add("clip_2", savedAt: Date().addingTimeInterval(-60))

        // First run: a note, then Settings › Memory › Forget everything (MemoryVaultView.startForgetAll).
        let first = makeVault(keys: keys, store: store, defaults: defaults)
        await first.unlock()
        guard case .saved = await first.save(MemorySaveRequest(text: "My gym locker is 214", kindHint: .fact,
                                                               source: .phoneTyped, surface: .phone)) else { return XCTFail("note") }
        XCTAssertTrue(first.beginForgetEverything())
        let window = MemoryForgetAllController(defaults: defaults)
        window.windowSeconds = 3_600   // this run dies inside its window: its end never comes
        window.begin(alsoHistory: true) { _ in
            XCTFail("the app died inside the window: its commit never runs")
            return ""
        }
        XCTAssertEqual(window.pending?.alsoHistory, true)
        // The app dies: nothing more of that run happens (its window lived in RAM).

        // Next launch: the vault finishes its own half at the unlock, as before.
        let next = makeVault(keys: keys, store: store, defaults: defaults)
        await next.unlock()
        XCTAssertEqual(next.state, .ready)
        XCTAssertTrue(next.records.isEmpty, "memory is wiped at the next unlock")
        let history = makeHistory()
        XCTAssertEqual(history.conversations.count, 1, "precondition: the next launch reads the History file")
        let clips = makeClips()
        let relaunched = MemoryForgetAllController(defaults: defaults)
        XCTAssertEqual(relaunched.unfinished?.alsoHistory, true, "the window's request outlived the app")

        let finishing = relaunched.resumeUnfinished(history: history, clips: clips, log: probeLog())
        XCTAssertTrue(history.conversations.isEmpty, "History goes at launch, at once")
        XCTAssertTrue(makeHistory().conversations.isEmpty, "and from its file")
        await finishing?.value
        XCTAssertEqual(ForgetAllClipServer.shared.deleted.sorted(), ["clip_1", "clip_2"], "the saved answers go too")
        XCTAssertNil(relaunched.unfinished, "nothing is left for a later launch")
        XCTAssertEqual(relaunched.result, MemoryPhoneCopy.forgetAllResumed(history: true, answersDeleted: true))
        XCTAssertNil(MemoryForgetAllController(defaults: defaults).resumeUnfinished(history: makeHistory(), clips: clips,
                                                                                    log: probeLog()), "and it runs once")
    }

    /// Undo inside the window, and a window that ends with its commit, leave nothing for the next launch: History and the
    /// saved answers stay after an Undo.
    func testUndoAndAFinishedCommitLeaveNothingForTheNextLaunch() async throws {
        let defaults = try makeDefaults()
        let history = makeHistory()
        talk(history, "Remind me about the dentist")
        ForgetAllClipServer.shared.add("clip_1", savedAt: Date().addingTimeInterval(-60))
        let window = MemoryForgetAllController(defaults: defaults)
        window.windowSeconds = 0.2

        window.begin(alsoHistory: true) { _ in
            XCTFail("undone: no commit")
            return ""
        }
        XCTAssertNotNil(window.unfinished, "kept while the window is open")
        window.undo()
        XCTAssertNil(window.unfinished, "Undo leaves nothing for the next launch")
        XCTAssertNil(MemoryForgetAllController(defaults: defaults).resumeUnfinished(history: history, clips: makeClips(),
                                                                                    log: probeLog()))
        XCTAssertEqual(history.conversations.count, 1, "History stays after Undo")
        XCTAssertTrue(ForgetAllClipServer.shared.deleted.isEmpty)

        var committed: [Bool] = []
        window.begin(alsoHistory: false) { alsoHistory in
            committed.append(alsoHistory)
            return MemoryPhoneCopy.forgetAllDone
        }
        XCTAssertEqual(window.unfinished?.alsoHistory, false, "the request is kept with its own choice")
        let deadline = Date().addingTimeInterval(3)
        while window.result == nil, Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(committed, [false])
        XCTAssertEqual(window.result, MemoryPhoneCopy.forgetAllDone)
        XCTAssertNil(window.unfinished, "the commit ran: nothing is left for the next launch")
    }

    /// Saved answers that cannot go now (offline) wait for the next launch; History goes once, at the first launch, so a
    /// conversation he has after it is never deleted by the retry. An answer saved after the window stays.
    func testSavedAnswersThatCannotGoYetWaitForTheNextLaunchAndHistoryGoesOnce() async throws {
        let defaults = try makeDefaults()
        ForgetAllClipServer.shared.add("clip_old", savedAt: Date().addingTimeInterval(-600))
        let window = MemoryForgetAllController(defaults: defaults)
        window.windowSeconds = 3_600   // this run dies inside its window: its end never comes
        window.begin(alsoHistory: true) { _ in
            XCTFail("the app died inside the window")
            return ""
        }

        // Next launch, offline: History goes, the saved answers wait.
        let history = makeHistory()
        talk(history, "What is my gym locker number?")
        ForgetAllClipServer.shared.down = true
        let offline = MemoryForgetAllController(defaults: defaults)
        await offline.resumeUnfinished(history: history, clips: makeClips(), log: probeLog())?.value
        XCTAssertTrue(history.conversations.isEmpty, "History goes at the first launch, online or not")
        XCTAssertTrue(ForgetAllClipServer.shared.deleted.isEmpty)
        XCTAssertEqual(offline.unfinished?.alsoHistory, false, "the saved answers wait; History is done")
        XCTAssertEqual(offline.result, MemoryPhoneCopy.forgetAllResumed(history: true, answersDeleted: false))

        // He talks again, saves an answer, and the next launch is online.
        talk(history, "Where is the nearest pharmacy?")
        ForgetAllClipServer.shared.add("clip_new", savedAt: Date().addingTimeInterval(3_600))
        ForgetAllClipServer.shared.down = false
        let online = MemoryForgetAllController(defaults: defaults)
        await online.resumeUnfinished(history: history, clips: makeClips(), log: probeLog())?.value
        XCTAssertEqual(history.conversations.count, 1, "the conversation after the first launch stays")
        XCTAssertEqual(ForgetAllClipServer.shared.deleted, ["clip_old"], "only what was saved before the window ended goes")
        XCTAssertEqual(ForgetAllClipServer.shared.remaining, ["clip_new"])
        XCTAssertNil(online.unfinished)
        XCTAssertEqual(online.result, MemoryPhoneCopy.forgetAllResumed(history: false, answersDeleted: true))
    }

    /// Wipe fixes (fix-up, the skeptic's should-fix): the app died inside a window, and the next launch could not delete
    /// the saved answers (offline), so the request waits and the Memory screen says Aster tries again when it opens. If he
    /// opens Forget everything again in that run, however that window ends (Undo, an Undo the vault could not honour, or its
    /// own end, whose commit deletes only the saved answers the screen had loaded: none offline), the first request must
    /// still wait. Before, the new window's request replaced it and its end cleared it, so the next online launch deleted
    /// nothing and clip_old stayed on Aster's server, although the screen had said it would go.
    func testHowEverASecondWindowEndsTheFirstOnesWaitingRequestStays() async throws {
        let defaults = try makeDefaults()
        ForgetAllClipServer.shared.add("clip_old", savedAt: Date().addingTimeInterval(-600))
        let window = MemoryForgetAllController(defaults: defaults)
        window.windowSeconds = 3_600   // this run dies inside its window: its end never comes
        window.begin(alsoHistory: false) { _ in
            XCTFail("the app died inside the window")
            return ""
        }
        let first = try XCTUnwrap(window.unfinished)

        // Next launch, offline: the request waits.
        ForgetAllClipServer.shared.down = true
        let run = MemoryForgetAllController(defaults: defaults)
        await run.resumeUnfinished(history: makeHistory(), clips: makeClips(), log: probeLog())?.value
        XCTAssertEqual(run.result, MemoryPhoneCopy.forgetAllResumed(history: false, answersDeleted: false))
        XCTAssertEqual(run.unfinished, first, "precondition: the request waits for the next launch")

        // The same run: Forget everything again (with History this time), then Undo.
        run.windowSeconds = 3_600
        run.begin(alsoHistory: true) { _ in
            XCTFail("undone")
            return ""
        }
        XCTAssertEqual(run.unfinished?.alsoHistory, true, "while it is open, the window keeps its own request")
        run.undo()
        XCTAssertEqual(run.result, MemoryPhoneCopy.forgetAllUndone)
        XCTAssertEqual(run.unfinished, first, "Undo puts the first request back")

        // Again, ended by an Undo the vault could not honour.
        run.begin(alsoHistory: false) { _ in
            XCTFail("cancelled")
            return ""
        }
        run.cancel(result: MemoryPhoneCopy.forgetAllUndoFailed)
        XCTAssertEqual(run.unfinished, first, "so does an Undo the vault could not honour")

        // Again, run to its end.
        run.windowSeconds = 0.1
        run.begin(alsoHistory: false) { _ in MemoryPhoneCopy.forgetAllDone }
        let deadline = Date().addingTimeInterval(3)
        while run.result == nil, Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(run.result, MemoryPhoneCopy.forgetAllDone, "precondition: the window ran to its end")
        XCTAssertEqual(run.unfinished, first, "and so does the window's own end")

        // The next launch is online: the first window's saved answer goes, as the earlier launch said it would.
        ForgetAllClipServer.shared.down = false
        let next = MemoryForgetAllController(defaults: defaults)
        await next.resumeUnfinished(history: makeHistory(), clips: makeClips(), log: probeLog())?.value
        XCTAssertEqual(ForgetAllClipServer.shared.deleted, ["clip_old"], "the first window's saved answer still goes")
        XCTAssertNil(next.unfinished)
    }

    /// The same, with a window opened while another one's end (its commit) is still running: the first request is carried
    /// on, never that window's own. Its commit deleted History, so a later launch must not delete History again: that would
    /// take the conversations he had since.
    func testAWindowOpenedWhileAnotherOnesEndRunsCarriesTheFirstRequestOn() async throws {
        let defaults = try makeDefaults()
        ForgetAllClipServer.shared.add("clip_old", savedAt: Date().addingTimeInterval(-600))
        let window = MemoryForgetAllController(defaults: defaults)
        window.windowSeconds = 3_600   // this run dies inside its window: its end never comes
        window.begin(alsoHistory: false) { _ in
            XCTFail("the app died inside the window")
            return ""
        }
        let first = try XCTUnwrap(window.unfinished)
        ForgetAllClipServer.shared.down = true
        let run = MemoryForgetAllController(defaults: defaults)
        await run.resumeUnfinished(history: makeHistory(), clips: makeClips(), log: probeLog())?.value
        XCTAssertEqual(run.unfinished, first, "precondition: the request waits for the next launch")

        // A second window, with History, runs to its end; its commit deletes History, then waits on its last step.
        let history = makeHistory()
        talk(history, "What is my gym locker number?")
        run.windowSeconds = 0.1
        var committing = false
        var finishCommit: CheckedContinuation<Void, Never>?
        run.begin(alsoHistory: true) { alsoHistory in
            if alsoHistory { history.deleteAll() }   // MemoryVaultView's commit
            committing = true
            await withCheckedContinuation { finishCommit = $0 }   // its last step (the saved answers) still on its way
            return MemoryPhoneCopy.forgetAllDone
        }
        var deadline = Date().addingTimeInterval(3)
        while !committing, Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(committing, "precondition: the second window's commit runs")
        XCTAssertTrue(history.conversations.isEmpty, "precondition: its History is gone")
        XCTAssertEqual(run.unfinished?.alsoHistory, true, "precondition: its own request stays while its commit runs")

        // A third window opens while that commit still runs; the commit ends; then he presses Undo.
        run.windowSeconds = 3_600
        run.begin(alsoHistory: false) { _ in
            XCTFail("undone")
            return ""
        }
        finishCommit?.resume()
        deadline = Date().addingTimeInterval(3)
        while run.result != MemoryPhoneCopy.forgetAllDone, Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(run.result, MemoryPhoneCopy.forgetAllDone, "precondition: the second window's commit ended")
        run.undo()
        XCTAssertEqual(run.unfinished, first, "the first request is back, never the second window's own (its end ran)")

        // He talks again; the next launch is online: the first window's saved answer goes, History stays.
        talk(history, "Where is the nearest pharmacy?")
        ForgetAllClipServer.shared.down = false
        let next = MemoryForgetAllController(defaults: defaults)
        await next.resumeUnfinished(history: history, clips: makeClips(), log: probeLog())?.value
        XCTAssertEqual(history.conversations.count, 1, "the conversation after the second window stays")
        XCTAssertEqual(ForgetAllClipServer.shared.deleted, ["clip_old"])
        XCTAssertNil(next.unfinished)
    }

    /// Wipe fixes (fix-up, the skeptic's should-fix): the retry deletes only what was saved before he tapped. Before, it cut
    /// off at the window's nominal end on the phone's clock (the tap + 30 s): the app died 1 s into the window, he reopened
    /// Aster at once, the first try failed (offline), and an answer he saved in the next ~29 s went with the later retry
    /// (the skeptic's probe: deleted=[clip_old, clip_after_relaunch]).
    func testTheRetryDeletesOnlyWhatWasSavedBeforeHeTapped() async throws {
        let defaults = try makeDefaults()
        ForgetAllClipServer.shared.add("clip_old", savedAt: Date().addingTimeInterval(-600))
        let window = MemoryForgetAllController(defaults: defaults)
        window.windowSeconds = 3_600   // this run dies 1 s into its window: its end never comes
        window.begin(alsoHistory: false) { _ in
            XCTFail("the app died inside the window")
            return ""
        }
        let tapped = try XCTUnwrap(window.unfinished?.startedAt)
        ForgetAllClipServer.shared.add("clip_just_before", savedAt: tapped.addingTimeInterval(-1))

        // He reopens Aster at once; the first try fails (offline).
        ForgetAllClipServer.shared.down = true
        let reopened = MemoryForgetAllController(defaults: defaults)
        await reopened.resumeUnfinished(history: makeHistory(), clips: makeClips(), log: probeLog())?.value
        XCTAssertNotNil(reopened.unfinished, "precondition: the request waits for the next launch")

        // "Save that", 2 s after the tap; then the next launch, online.
        ForgetAllClipServer.shared.add("clip_after_relaunch", savedAt: tapped.addingTimeInterval(2))
        ForgetAllClipServer.shared.down = false
        let online = MemoryForgetAllController(defaults: defaults)
        await online.resumeUnfinished(history: makeHistory(), clips: makeClips(), log: probeLog())?.value
        XCTAssertEqual(ForgetAllClipServer.shared.deleted.sorted(), ["clip_just_before", "clip_old"],
                       "what was saved before the tap goes")
        XCTAssertEqual(ForgetAllClipServer.shared.remaining, ["clip_after_relaunch"], "an answer saved after the tap stays")
        XCTAssertNil(online.unfinished)
    }

    /// Wipe fixes (fix-up, the skeptic's nit): the vault's begin and Undo run the import owners' hooks (2779670), so a crash
    /// inside one must find his request and the vault's own flag agreeing. The window keeps his request before the vault
    /// hides anything, and puts it back (here: none) before the vault brings everything back; a begin the vault refuses
    /// leaves a waiting request as it was and opens no window. Before, MemoryVaultView called the vault first: a hook saw
    /// "vaultFlag=true request=false" at the start (a crash there wiped memory at the next unlock but kept History and the
    /// saved answers) and "vaultFlag=false request=true" at Undo (a crash there deleted History and the saved answers at the
    /// next launch, after he had pressed Undo).
    func testTheRequestAndTheVaultsFlagAgreeWhenTheVaultsHooksRun() async throws {
        let defaults = try makeDefaults()
        let vault = makeVault(keys: ForgetAllKeys(), store: ForgetAllStore(), defaults: defaults)
        await vault.unlock()
        let window = MemoryForgetAllController(defaults: defaults)
        window.windowSeconds = 3_600
        var seen: [String] = []
        vault.onImportChanged.append {
            seen.append("vaultFlag=\(defaults.bool(forKey: "aster.memory.v2.pendingForgetAll")) request=\(window.unfinished != nil)")
        }

        // MemoryVaultView.startForgetAll, then its Undo banner.
        XCTAssertTrue(window.begin(alsoHistory: true, hide: { vault.beginForgetEverything() }) { _ in
            XCTFail("undone")
            return ""
        })
        XCTAssertTrue(vault.forgetEverythingPending, "precondition: the vault hid everything")
        window.undo(restore: { vault.undoForgetEverything() })
        XCTAssertEqual(seen, ["vaultFlag=true request=true", "vaultFlag=false request=false"],
                       "a crash inside a hook finds the vault's flag and his request agreeing")
        XCTAssertEqual(window.result, MemoryPhoneCopy.forgetAllUndone)
        XCTAssertNil(window.unfinished)
        XCTAssertNil(window.pending)

        // An Undo the vault cannot honour says so, and leaves nothing for a later launch either.
        XCTAssertTrue(window.begin(alsoHistory: true, hide: { vault.beginForgetEverything() }) { _ in
            XCTFail("undone")
            return ""
        })
        window.undo(restore: { false })
        XCTAssertEqual(window.result, MemoryPhoneCopy.forgetAllUndoFailed)
        XCTAssertNil(window.unfinished)
        XCTAssertTrue(vault.undoForgetEverything(), "tidy: the vault's own window")

        // A request a launch left waiting; a begin the vault refuses (Memory off) leaves it as it was, and opens no window.
        let died = MemoryForgetAllController(defaults: defaults)
        died.windowSeconds = 3_600   // that run died inside its window
        died.begin(alsoHistory: false) { _ in
            XCTFail("the app died inside the window")
            return ""
        }
        let waiting = try XCTUnwrap(died.unfinished)
        vault.lockDown()
        let next = MemoryForgetAllController(defaults: defaults)
        XCTAssertFalse(next.begin(alsoHistory: true, hide: { vault.beginForgetEverything() }) { _ in
            XCTFail("refused: no window")
            return ""
        })
        XCTAssertEqual(next.unfinished, waiting, "the waiting request is left as it was")
        XCTAssertNil(next.pending)
    }
}

// MARK: - Stubs

/// Aster's saved-answer routes for these tests: `GET /api/device/clips` lists them, `POST /api/device/clips/delete {id}`
/// removes one. `down`: every request answers 503.
private final class ForgetAllClipServer: @unchecked Sendable {
    static let shared = ForgetAllClipServer()
    private let lock = NSLock()
    private var clips: [(id: String, savedAt: Double)] = []
    private var deletedIds: [String] = []
    private var isDown = false

    func reset() {
        lock.lock(); defer { lock.unlock() }
        clips = []
        deletedIds = []
        isDown = false
    }

    func add(_ id: String, savedAt: Date) {
        lock.lock(); defer { lock.unlock() }
        clips.append((id, savedAt.timeIntervalSince1970))
    }

    var down: Bool {
        get { lock.lock(); defer { lock.unlock() }; return isDown }
        set { lock.lock(); defer { lock.unlock() }; isDown = newValue }
    }

    var deleted: [String] { lock.lock(); defer { lock.unlock() }; return deletedIds }
    var remaining: [String] { lock.lock(); defer { lock.unlock() }; return clips.map(\.id) }

    func handle(method: String, path: String, body: [String: Any]?) -> (status: Int, body: Data) {
        lock.lock(); defer { lock.unlock() }
        if isDown { return (503, Data(#"{"error":"unavailable"}"#.utf8)) }
        func list() -> Data {
            let rows: [[String: Any]] = clips.map { ["id": $0.id, "title": "Saved answer", "text": "A synthetic answer",
                                                     "savedAt": $0.savedAt] }
            return (try? JSONSerialization.data(withJSONObject: ["clips": rows, "limit": 50])) ?? Data()
        }
        switch (method, path) {
        case ("GET", "/api/device/clips"):
            return (200, list())
        case ("POST", "/api/device/clips/delete"):
            let id = body?["id"] as? String ?? ""
            clips.removeAll { $0.id == id }
            deletedIds.append(id)
            return (200, list())
        default:
            return (404, Data(#"{"error":"not_found"}"#.utf8))
        }
    }
}

private final class ForgetAllClipProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let body = Self.bodyData(request).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let reply = ForgetAllClipServer.shared.handle(method: request.httpMethod ?? "GET", path: url.path, body: body)
        guard let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URLSession hands a custom protocol the body as a stream.
    private static func bodyData(_ request: URLRequest) -> Data? {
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

/// A memory key store for these tests: `destroy` drops the key and the next load makes a new one, as the Keychain does.
private final class ForgetAllKeys: MemoryKeyStore, @unchecked Sendable {
    private var key: Data?
    func loadOrCreateMasterKey() throws -> Data {
        if let key { return key }
        let new = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        key = new
        return new
    }
    func hasSyncedCopy() -> Bool { false }
    func setSyncedCopy(_ enabled: Bool) throws {}
    func adoptSyncedCopyIfPresent() throws -> Bool { false }
    func destroy() throws { key = nil }
}

/// The vault's rows for these tests; the same object across both runs is the store on disk.
private final class ForgetAllStore: MemoryBlobStore {
    private var rows: [UUID: MemoryBlobRow] = [:]
    func allRows() throws -> [MemoryBlobRow] { Array(rows.values) }
    func upsert(_ row: MemoryBlobRow) throws { rows[row.id] = row }
    func delete(id: UUID) throws { rows[id] = nil }
    func destroy() throws { rows = [:] }
}
