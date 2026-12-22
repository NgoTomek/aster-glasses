// s1023 journal J1/J7: source pins for the one-statement hooks the journal hangs on (another track edits the same
// functions), the app wiring (critique C10a, C13, C19), both Xcode projects (critique C3) and the rule that nothing in
// the conversation path reads the journal back. Run from a cache copy (macOS privacy blocks ~/Documents reads).

import XCTest

final class ConversationJournalWiringTests: XCTestCase {
    private func source(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    /// The body of the first `marker` function, up to its closing brace at the same indentation.
    private func body(_ marker: String, in text: String, indent: String = "    ") throws -> String {
        let start = try XCTUnwrap(text.range(of: marker), "missing \(marker)")
        let rest = text[start.lowerBound...]
        let end = rest.range(of: "\n" + indent + "}\n")?.upperBound ?? rest.endIndex
        return String(rest[..<end])
    }

    private func assertOrder(_ text: String, _ first: String, before second: String, file: StaticString = #filePath,
                             line: UInt = #line) {
        guard let a = text.range(of: first), let b = text.range(of: second) else {
            return XCTFail("missing \(first) or \(second)", file: file, line: line)
        }
        XCTAssertLessThan(a.lowerBound, b.lowerBound, "\(first) must come before \(second)", file: file, line: line)
    }

    func testWearerHookRunsBeforeTheSideTalkAndLateReturns() throws {
        let fn = try body("func handleWearerTranscript", in: try source("AsterPocket/Conversation/ConversationController+Events.swift"))
        assertOrder(fn, "let isCurrent =", before: "history?.journal?.wearer(")
        assertOrder(fn, "history?.journal?.wearer(", before: "if let itemId, sideTalkItemIds.contains(itemId) {")
        assertOrder(fn, "history?.journal?.wearer(", before: "if let itemId, !isCurrent {")
        XCTAssertTrue(fn.contains("history?.journal?.wearer(text, item: itemId, current: isCurrent"),
                      "typed turns keep item nil (critique C17)")
        XCTAssertTrue(fn.contains("memo: memo != nil"), "critique C7")
        XCTAssertEqual(fn.components(separatedBy: "journal").count - 1, 2, "one statement (and its comment)")
    }

    func testAsterAndResponseHooksExist() throws {
        let events = try source("AsterPocket/Conversation/ConversationController+Events.swift")
        let aster = try body("func asterSpoke", in: events)
        assertOrder(aster, "guard !t.isEmpty else { return }", before: "history?.journal?.aster(t, response: currentResponseId")
        let done = try body("private func responseDone", in: events)
        assertOrder(done, "noteSideTalkItem()", before: "history?.journal?.responseDone(")
        XCTAssertTrue(done.contains("calls: calls,"), "the calls with their arguments (critique C8)")
    }

    func testToolRouterHooksCoverEveryCallAndEveryStoredResult() throws {
        let router = try source("AsterPocket/Realtime/ToolRouter.swift")
        let completed = try body("func handleCompleted", in: router)
        assertOrder(completed, "output = [\"error\": \"unknown_tool\"]", before: "self.journal?.tool(call, output: output")
        assertOrder(completed, "self.journal?.tool(call, output: output", before: "guard gen == self.generation else {")
        let store = try body("private func storeResult", in: router)
        XCTAssertTrue(store.contains("journal?.searchResult(callId: taskId, query: query, result: result)"))
        // storeResult is the one funnel of quick, longer look and research answers, and (wave 2 cloud bridge, P8b) of
        // machine-job results through storeExternalResult, so the journal's searchResult hook fires for them too.
        XCTAssertEqual(router.components(separatedBy: "storeResult(").count - 1, 4,
                       "the definition, its two callers and storeExternalResult")
        XCTAssertTrue(try body("func storeExternalResult(", in: router).contains("storeResult(result, query: query, taskId: taskId)"))
        // Quality 25 Oct r3 follow-up: a response the router asked for is tied to the results it delivers, once the
        // delivery book has bound them to it.
        let created = try body("func noteResponseCreated(", in: router)
        assertOrder(created, "deliveries.noteResponseCreated(id: id", before: "journal?.responseDelivers(id, calls:")
    }

    func testHistoryStoreHooksCoverBeginCardSourcesOffRecordEndDeleteClearAll() throws {
        let h = try source("AsterPocket/Conversation/HistoryStore.swift")
        XCTAssertTrue(try body("func begin(", in: h).contains("journal?.historyBegan(record.id, at: at)"))
        XCTAssertTrue(try body("func appendCard(", in: h).contains("journal?.historyCard(kind: kind, summary: summary"))
        XCTAssertTrue(try body("func appendSources(", in: h).contains("journal?.historySources(links)"))
        XCTAssertTrue(try body("func setOffRecord()", in: h).contains("journal?.historyOffRecord(id)"))
        XCTAssertTrue(try body("func end(at:", in: h).contains("journal?.historyEnded(ended, at: at)"))
        XCTAssertTrue(try body("func delete(_ id: UUID)", in: h).contains("journal?.historyDeleted([id])"))
        XCTAssertTrue(try body("func deleteAll()", in: h).contains("journal?.historyDeleted(nil)"))
        XCTAssertTrue(h.contains("init(directory: URL? = nil, retention: HistoryRetention = .d7)"), "J4: the stored retention")
    }

    func testAppWiringRegistersForgetUndoObserverAndBackfill() throws {
        let wiring = try source("AsterPocket/App/AppModel+Journal.swift")
        let wire = try body("func wireJournal()", in: wiring)
        XCTAssertTrue(wire.contains("guard !ConversationJournal.runningUnderTests"), "critique C19")
        XCTAssertTrue(wire.contains("vault.onForget.append"))
        XCTAssertTrue(wire.contains("vault.onUndoForget.append"))
        XCTAssertFalse(wiring.contains("onWipe"), "critique C13: Forget everything reaches the journal only through History")
        XCTAssertTrue(wire.contains("journal.attach(to: log)"))
        XCTAssertTrue(wire.contains("history.journal = journal") && wire.contains("tools.journal = journal"))
        XCTAssertTrue(wire.contains("journal.onCountChanged = { [weak self] in self?.objectWillChange.send() }"),
                      "the Privacy row and the Developer section follow the count")
        let model = try source("AsterPocket/App/AppModel.swift")
        assertOrder(model, "wirePatchM5()", before: "wireJournal()")
        XCTAssertTrue(try body("private func applyConversationSettings()", in: model).contains("applyJournalSettings()"))
        XCTAssertTrue(model.contains("HistoryStore(retention: settings.experience.historyRetention)"))
        XCTAssertTrue(model.contains("ConversationJournalMigration.applyIfNeeded(&settings.experience)"))
    }

    /// Critique C10a: the backfill copies the archive only after its queued deletes were replayed.
    func testBackfillHookRunsAfterReplayPending() throws {
        let fn = try body("private func unlockMemoryArchive()", in: try source("AsterPocket/App/AppModel+Memory.swift"))
        assertOrder(fn, "learner.replayPending()", before: "journalArchiveUnlocked(learner.archive)")
        assertOrder(fn, "journalArchiveUnlocked(learner.archive)", before: "learner.retryPending()")
    }

    func testProbeObserverFiltersJournalEventsFirstAndIsCalledOutsideTheLock() throws {
        let store = try body("func observe(ev: String", in: try source("AsterPocket/Conversation/Logic/ConversationJournalStore.swift"))
        assertOrder(store, "if ev.hasPrefix(\"journal_\") { return }", before: "lock.lock()")
        let probe = try body("func log(_ ev: String", in: try source("AsterPocket/Probe/ProbeLog.swift"))
        assertOrder(probe, "lock.unlock()\n        for sink in sinks", before: "for watcher in watchers")
    }

    func testNothingInTheConversationPathReadsTheJournal() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        // The hooks only hand values to the journal (Quality 25 Oct r3 follow-up: responseDelivers, the calls a response
        // the router asked for delivers; Quality 25 Oct r3 final fix-up: notePrivateCall, a private machine job's line
        // that is no call of the model's); none of them reads it back.
        let allowed: Set<String> = ["wearer", "aster", "responseDone", "tool", "searchResult", "historyBegan", "historyCard",
                                    "historySources", "historyOffRecord", "historyEnded", "historyDeleted", "responseDelivers",
                                    "notePrivateCall"]
        for folder in ["AsterPocket/Conversation", "AsterPocket/Realtime"] {
            let dir = root.appendingPathComponent(folder)
            for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where name.hasSuffix(".swift") {
                guard name != "ConversationJournal.swift" else { continue }
                let text = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
                for range in text.occurrences(of: "journal?.") {
                    let call = text[range.upperBound...].prefix { $0.isLetter }
                    XCTAssertTrue(allowed.contains(String(call)), "\(name): journal?.\(call)")
                }
                XCTAssertFalse(text.contains("fileURLs()") || text.contains("loadedState()"), name)
                XCTAssertFalse(text.contains("JournalSchema.folderName"), "\(name) reads the journal folder")
            }
        }
    }

    /// Critique C3: the founder's installed build is the no-share project; both projects compile the journal.
    func testBothProjectsCompileTheJournal() throws {
        for project in ["AsterPocket.xcodeproj/project.pbxproj", "AsterPocketNoShare.xcodeproj/project.pbxproj"] {
            let pbx = try source(project)
            for file in ["ConversationJournal.swift", "ConversationJournalStore.swift", "ConversationJournalFormat.swift",
                         "ConversationJournalBackfill.swift", "ConversationJournalSettings.swift", "AppModel+Journal.swift"] {
                XCTAssertTrue(pbx.contains(file), "\(project) is missing \(file)")
            }
        }
    }
}

private extension String {
    func occurrences(of needle: String) -> [Range<String.Index>] {
        var out: [Range<String.Index>] = []
        var from = startIndex
        while let r = range(of: needle, range: from..<endIndex) {
            out.append(r)
            from = r.upperBound
        }
        return out
    }
}
