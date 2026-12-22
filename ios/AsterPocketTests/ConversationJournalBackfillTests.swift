// s1023 journal J3/J7: the one-time backfill (Conversation/Logic/ConversationJournalBackfill.swift and the store's pass),
// with critique C10 (no resurrection, forgets during the pass, single flight). Synthetic archive transcripts and History
// records only; no real conversation text.

import XCTest

final class ConversationJournalBackfillTests: XCTestCase {
    private var dir: URL!
    private var fs: RecordingJournalFS!
    private var events: JournalEventLog!
    private var store: ConversationJournalStore!
    private let t0 = Date(timeIntervalSince1970: 1_791_000_000)
    private let context = JournalHeaderContext(build: ["uuid": "aaaabbbb"], device: ["model": "iPhone18,1"], settings: [:])

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("journal-bf-\(UUID().uuidString)", isDirectory: true)
        fs = RecordingJournalFS()
        events = JournalEventLog()
        store = makeStore()
        store.setEnabled(true)
    }

    override func tearDown() {
        store.drain()
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func makeStore() -> ConversationJournalStore {
        let events = self.events!
        let s = ConversationJournalStore(directory: dir, fs: fs, log: { ev, data in events.add(ev, data) })
        s.setEnabled(true)
        return s
    }

    // MARK: Fixtures

    private func line(_ you: Bool, _ text: String, _ offset: Double, private isPrivate: Bool? = nil,
                      forgotten: String? = nil) -> MemoryTranscriptLine {
        var l = MemoryTranscriptLine(id: UUID(), speaker: you ? .you : .aster, text: text, at: t0.addingTimeInterval(offset))
        l.isPrivate = isPrivate
        l.forgottenBy = forgotten
        return l
    }

    private func transcript(_ id: UUID = UUID(), start: Double = 0, _ lines: [MemoryTranscriptLine]) -> MemoryTranscript {
        var t = MemoryTranscript(id: id, startedAt: t0.addingTimeInterval(start))
        t.lines = lines
        t.endedAt = lines.last?.at.addingTimeInterval(5)
        return t
    }

    private func history(_ id: UUID = UUID(), start: Double = 0, topic: String = "Train times",
                         lines: [(Bool, String)] = [(true, "when is the next train to Leeds"), (false, "The next one is at 10:42.")],
                         cards: [JournalBackfill.HistoryConversation.Card] = [],
                         sources: [JournalLink] = []) -> JournalBackfill.HistoryConversation {
        JournalBackfill.HistoryConversation(
            id: id, startedAt: t0.addingTimeInterval(start), endedAt: t0.addingTimeInterval(start + 60), topic: topic,
            lines: lines.enumerated().map { i, l in .init(you: l.0, text: l.1, at: t0.addingTimeInterval(start + Double(i) * 5),
                                                          addressed: l.0 ? true : nil) },
            cards: cards, sources: sources)
    }

    /// The same stored lines (offsets in seconds) as an archive transcript and as a History-only conversation 1000 s
    /// later. The archive marks the `privately` lines private and the `forgotten` ones forgotten; History has no marks
    /// (the backfill's own tracker and the forgotten shapes decide there).
    private func archiveAndHistory(_ stored: [(you: Bool, text: String, at: Double)], privately: Set<String> = [],
                                   forgotten: Set<String> = []) -> (MemoryTranscript, JournalBackfill.HistoryConversation) {
        let archived = transcript(UUID(), stored.map { line($0.you, $0.text, $0.at, private: privately.contains($0.text) ? true : nil,
                                                            forgotten: forgotten.contains($0.text) ? "fp1" : nil) })
        let start = t0.addingTimeInterval(1000)
        let historyOnly = JournalBackfill.HistoryConversation(
            id: UUID(), startedAt: start, endedAt: start.addingTimeInterval((stored.last?.at ?? 0) + 10), topic: "Weather",
            lines: stored.map { .init(you: $0.you, text: $0.text, at: start.addingTimeInterval($0.at),
                                      addressed: $0.you ? true : nil) })
        return (archived, historyOnly)
    }

    private func files() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { JournalFileName.parse($0.lastPathComponent) != nil }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func records(_ url: URL) -> [JournalFields] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return data.split(separator: 0x0A).compactMap { JSONValue.decode(Data($0))?.objectValue }
    }

    private func file(_ id: UUID) -> URL? { files().first { $0.lastPathComponent.contains(JournalFileName.id8(id)) } }

    private func run(_ source: JournalBackfill.Source, archive: Bool = true, on s: ConversationJournalStore? = nil) {
        let target = s ?? store!
        let done = { self.events.named("journal_backfill").filter { $0["phase"] == "done" }.count }
        let before = done()
        target.backfill(archiveAvailable: archive, context: context) { source }
        // Blocks re-enqueue themselves: drain until this pass logged `done` (a pass that never starts logs nothing).
        for _ in 0..<200 {
            target.drain()
            if done() > before { break }
        }
    }

    // MARK: Mapping

    func testArchiveConversationBecomesAJournalFile() throws {
        let id = UUID()
        let t = transcript(id, [line(true, "how long to walk to the station", 1), line(false, "About twelve minutes.", 3),
                                line(true, "and by bus", 9), line(false, "Six minutes on the 24.", 11)])
        run(JournalBackfill.Source(archive: [t]))
        let url = try XCTUnwrap(file(id))
        let recs = records(url)
        XCTAssertEqual(recs.map { $0["t"]?.stringValue ?? "" }, ["header", "you", "aster", "you", "aster", "end"])
        XCTAssertEqual(recs[0]["source"], "archive")
        XCTAssertEqual(recs[0]["conversation"]?.stringValue, id.uuidString)
        XCTAssertNotNil(recs[0]["backfilled"]?.stringValue)
        XCTAssertEqual(recs[0]["run"], .null, "the original run is unknown")
        XCTAssertEqual(recs[1]["addressed"], .bool(true), "the archive keeps addressed lines only")
        XCTAssertEqual(recs[1]["item"], .null)
        XCTAssertEqual(recs.map { $0["seq"]?.intValue ?? -1 }, Array(0..<6))
        XCTAssertEqual(recs.last?["at"]?.stringValue, JournalTime.iso(t.endedAt!))
    }

    func testForgottenArchiveLinesAreSkipped() throws {
        let id = UUID()
        run(JournalBackfill.Source(archive: [transcript(id, [line(true, "my bike lock is blue", 1, forgotten: "fp1"),
                                                             line(true, "what time is it", 5)])]))
        let recs = records(try XCTUnwrap(file(id)))
        XCTAssertEqual(recs.filter { $0["t"] == "you" }.compactMap { $0["text"]?.stringValue }, ["what time is it"])
        let started = events.named("journal_backfill").first { $0["phase"] == "started" }
        XCTAssertEqual(started?["skipped_forgotten"], .int(1))
    }

    /// s1023 review (the history track's R2 turn rule): a forgotten wearer line takes its turn with it, Aster's echo and
    /// the History card shown in that turn included; the next turn stays. A topic that repeats the line is dropped.
    func testAForgottenWearerLineTakesItsTurnWithIt() throws {
        let id = UUID()
        let t = transcript(id, [line(true, "I was diagnosed with type 2 diabetes last week", 1, forgotten: "fp1"),
                                line(false, "That's a lot to take in; diet and walking help a lot.", 3),
                                line(true, "what's on at the cinema", 20), line(false, "Two films tonight.", 22)])
        let h = history(id, topic: "I was diagnosed with type 2 diabetes last week",
                        cards: [.init(kind: "answer", summary: "Diet · Walking", sent: true, at: t0.addingTimeInterval(4)),
                                .init(kind: "list", summary: "Films · Two tonight", sent: true, at: t0.addingTimeInterval(23))])
        run(JournalBackfill.Source(archive: [t], history: [h]))
        let url = try XCTUnwrap(file(id))
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        for gone in ["diabetes", "a lot to take in", "Diet"] { XCTAssertFalse(text.contains(gone), gone) }
        let recs = records(url)
        XCTAssertEqual(recs.map { $0["t"]?.stringValue ?? "" }, ["header", "you", "aster", "card", "end"])
        XCTAssertNil(recs[0]["topic"], "the topic repeats a forgotten line")
        let started = events.named("journal_backfill").first { $0["phase"] == "started" }
        XCTAssertEqual(started?["skipped_forgotten"], .int(3), "the line, its echo and its card")
    }

    /// s1023 review: archive lines, History cards and links that match a forgotten note's shape stay out (the archive marks
    /// only lines that ground the note when it is forgotten), and so does a private topic.
    func testLinesCardsAndLinksMatchingAForgottenNoteAndPrivateTopicsStayOut() throws {
        let shapes = [MemoryExtraction.forgottenShape("Sister Mia is pregnant")]
        let a = UUID(), b = UUID()
        let t = transcript(a, [line(true, "how far is the station", 1), line(false, "Sister Mia is pregnant, you said.", 3),
                               line(true, "and the bus", 10)])
        let h = history(a, topic: "how far is the station",
                        cards: [.init(kind: "answer", summary: "Mia · pregnant · sister", sent: true, at: t0.addingTimeInterval(11))],
                        sources: [JournalLink(title: "Pregnant sister Mia news", url: "https://example.org/a"),
                                  JournalLink(title: "Bus times", url: "https://example.org/b")])
        let privateTopic = history(b, start: 100, topic: "remember privately that my therapist is Dr Lee",
                                   lines: [(true, "remember privately that my therapist is Dr Lee"), (false, "Saved.")])
        run(JournalBackfill.Source(archive: [t], forgottenShapes: shapes, history: [h, privateTopic]))
        let ra = try XCTUnwrap(file(a))
        let ta = String(decoding: try Data(contentsOf: ra), as: UTF8.self)
        XCTAssertFalse(ta.contains("Mia"), ta)
        XCTAssertTrue(ta.contains("and the bus"))
        XCTAssertEqual(records(ra).first?["topic"], "how far is the station")
        XCTAssertEqual(records(ra).first { $0["t"] == "sources" }?["links"]?.arrayValue?.count, 1)
        let rb = try XCTUnwrap(file(b))
        XCTAssertNil(records(rb).first?["topic"])
        XCTAssertFalse(String(decoding: try Data(contentsOf: rb), as: UTF8.self).contains("Dr Lee"))
    }

    /// s1023 review: a conversation History still holds gets a file even when every line was forgotten, so the Mac renders
    /// that (empty) file and not History's own copy, which keeps the forgotten words.
    func testAConversationWhoseLinesWereAllForgottenStillGetsAFile() throws {
        let shapes = [MemoryExtraction.forgottenShape("My bike lock is the blue one by the gate")]
        let archived = UUID(), historyOnly = UUID(), archiveOnly = UUID()
        let t1 = transcript(archived, [line(true, "my bike lock is the blue one by the gate", 1, forgotten: "fp1"),
                                       line(false, "Noted, the blue one.", 2)])
        let t2 = transcript(archiveOnly, start: 50, [line(true, "my bike lock is the blue one by the gate", 51, forgotten: "fp1")])
        let h1 = history(archived, lines: [(true, "my bike lock is the blue one by the gate"), (false, "Noted, the blue one.")])
        let h2 = history(historyOnly, start: 100, topic: "my bike lock is the blue one by the gate",
                         lines: [(true, "my bike lock is the blue one by the gate"), (false, "Noted, the blue one.")])
        run(JournalBackfill.Source(archive: [t1, t2], forgottenShapes: shapes, history: [h1, h2]))
        for id in [archived, historyOnly] {
            let url = try XCTUnwrap(file(id))
            XCTAssertEqual(records(url).map { $0["t"]?.stringValue ?? "" }, ["header", "end"])
            XCTAssertFalse(String(decoding: try Data(contentsOf: url), as: UTF8.self).lowercased().contains("bike"))
        }
        XCTAssertNil(file(archiveOnly), "History does not hold it: nothing to cover")
    }

    /// s1023 review: memory cards from History keep no note text in the journal.
    func testBackfilledMemoryCardsKeepNoNoteText() throws {
        let h = history(cards: [.init(kind: "memory_recalled", summary: "Bike lock is the blue one by the gate", sent: true,
                                      at: t0.addingTimeInterval(1))])
        run(JournalBackfill.Source(archive: nil, history: [h]), archive: false)
        let url = try XCTUnwrap(file(h.id))
        let card = records(url).first { $0["t"] == "card" }
        XCTAssertNil(card?["summary"])
        XCTAssertEqual(card?["len"], .int(37))
        XCTAssertFalse(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("blue one"))
    }

    /// s1023 review: with memory off, an archive left on the phone holds the forgotten notes' shapes, so History waits.
    func testHistoryOnlyPassWaitsForAnArchiveLeftOnThePhone() throws {
        var x = ExperienceSettings()
        x.memoryEnabled = false
        XCTAssertTrue(ConversationJournalPolicy.historyOnlyBackfill(x))
        XCTAssertFalse(ConversationJournalPolicy.historyOnlyBackfill(x, archiveOnDisk: true))
        let archiveDir = dir.appendingPathComponent("MemoryArchive", isDirectory: true)
        XCTAssertFalse(MemoryTranscriptArchive.storedStateExists(in: archiveDir))
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: archiveDir.appendingPathComponent("state.bin"))
        XCTAssertTrue(MemoryTranscriptArchive.storedStateExists(in: archiveDir))
        XCTAssertFalse(MemoryTranscriptArchive.storedStateExists(in: nil))
    }

    /// s1023 merge: the history track archives lookups as `aside` lines (speaker aster); they are not Aster's speech.
    func testArchivedLookupLinesAreNotWrittenAsSpeech() throws {
        let id = UUID()
        var ask = line(false, "ferry times Portsmouth to Fishbourne Saturday", 2)
        ask.aside = "ask"
        ask.tool = "quick_search"
        var result = line(false, "Hourly from 07:00; last at 21:00.", 6)
        result.aside = "result"
        result.tool = "quick_search"
        run(JournalBackfill.Source(archive: [transcript(id, [line(true, "when do the ferries go on Saturday", 1), ask, result,
                                                             line(false, "Every hour from seven.", 8)])]))
        let url = try XCTUnwrap(file(id))
        let recs = records(url)
        XCTAssertEqual(recs.map { $0["t"]?.stringValue ?? "" }, ["header", "you", "aster", "end"])
        XCTAssertEqual(recs[2]["text"]?.stringValue, "Every hour from seven.")
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        XCTAssertFalse(text.contains("Fishbourne"), "the ask is not speech")
        XCTAssertFalse(text.contains("21:00"), "the result is not speech")
        let started = events.named("journal_backfill").first { $0["phase"] == "started" }
        XCTAssertEqual(started?["skipped_lookups"], .int(2))
        XCTAssertEqual(started?["lines"], .int(2))
    }

    func testPrivateArchiveLinesAreMarkedPrivate() throws {
        let id = UUID()
        run(JournalBackfill.Source(archive: [transcript(id, [line(true, "the spare key is under the green pot", 1, private: true),
                                                             line(true, "remember something privately", 20),
                                                             line(true, "the alarm code is behind the clock", 25)])]))
        let url = try XCTUnwrap(file(id))
        let you = records(url).filter { $0["t"] == "you" }
        XCTAssertEqual(you.map { $0["text"] }, Array(repeating: .string(JournalSchema.privateToken), count: 3))
        XCTAssertFalse(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("green pot"))
    }

    /// S1023 fix privacy#3: Aster's echo of a "remember privately" line is `[private]` with its length, in an archive
    /// transcript and in a History-only conversation alike. As live, so is an Aster line within the 60 s window after the
    /// private line although the next wearer line came in between; an Aster line past the window is clear.
    func testAstersEchoOfAPrivateLineIsPrivateInArchiveAndHistoryConversations() throws {
        let echo = "Okay, I'll keep your Monday lawyer appointment private."
        let said = "remember privately that I'm seeing a lawyer on Monday"
        let (t, historyOnly) = archiveAndHistory([
            (true, said, 1), (false, echo, 3), (true, "what's the weather tomorrow", 20), (false, "Sunny and mild.", 22),
            (true, "and at the weekend", 80), (false, "Rain on Saturday.", 82),
        ], privately: [said])
        run(JournalBackfill.Source(archive: [t], history: [historyOnly]))
        for (id, source) in [(t.id, "archive"), (historyOnly.id, "history")] {
            let url = try XCTUnwrap(file(id))
            let body = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            XCTAssertFalse(body.contains("lawyer"), body)
            XCTAssertFalse(body.contains("Monday"), body)
            let recs = records(url)
            XCTAssertEqual(recs.first?["source"], .string(source))
            let asters = recs.filter { $0["t"] == "aster" }
            XCTAssertEqual(asters.first?["text"], .string(JournalSchema.privateToken), source)
            XCTAssertEqual(asters.first?["private"], .bool(true), source)
            XCTAssertEqual(asters.first?["len"], .int(echo.count), source)
            // "Sunny and mild." is 21 s after the private line (inside the window, past the next wearer line);
            // "Rain on Saturday." is 81 s after it.
            XCTAssertEqual(asters.map { $0["text"] },
                           [.string(JournalSchema.privateToken), .string(JournalSchema.privateToken), "Rain on Saturday."], source)
            XCTAssertEqual(asters.map { $0["len"] }, [.int(echo.count), .int("Sunny and mild.".count), nil], source)
        }
    }

    /// S1023 fix privacy#3: a private turn lasts until the next wearer line, past the 60 s window. Aster's second line,
    /// 69 s after the private line with no wearer line in between, is `[private]` with its length (the window alone would
    /// leave it clear); the next turn is clear. In an archive transcript and a History-only conversation alike.
    func testAPrivateTurnKeepsAstersLinesPrivatePastTheWindowInArchiveAndHistoryConversations() throws {
        let echo = "Okay, I'll keep your Monday lawyer appointment private."
        let said = "remember privately that I'm seeing a lawyer on Monday"
        let later = "And I'll remind you on Sunday."
        let (t, historyOnly) = archiveAndHistory([
            (true, said, 1), (false, echo, 3), (false, later, 70),
            (true, "what's the weather tomorrow", 150), (false, "Sunny and mild.", 152),
        ], privately: [said])
        run(JournalBackfill.Source(archive: [t], history: [historyOnly]))
        for (id, source) in [(t.id, "archive"), (historyOnly.id, "history")] {
            let url = try XCTUnwrap(file(id))
            let body = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            for gone in ["lawyer", "Monday", "Sunday"] { XCTAssertFalse(body.contains(gone), "\(source): \(gone)") }
            let recs = records(url)
            XCTAssertEqual(recs.first?["source"], .string(source))
            XCTAssertEqual(recs.filter { $0["t"] == "you" }.map { $0["text"] },
                           [.string(JournalSchema.privateToken), "what's the weather tomorrow"], source)
            let asters = recs.filter { $0["t"] == "aster" }
            XCTAssertEqual(asters.map { $0["text"] }, [.string(JournalSchema.privateToken), .string(JournalSchema.privateToken),
                                                       "Sunny and mild."], source)
            XCTAssertEqual(asters.map { $0["private"] == .bool(true) }, [true, true, false], source)
            // The 70 s line: 69 s after the private line, past the window, still in its turn.
            XCTAssertEqual(asters.map { $0["len"] }, [.int(echo.count), .int(later.count), nil], source)
        }
        let started = events.named("journal_backfill").first { $0["phase"] == "started" }
        XCTAssertEqual(started?["private"], .int(6), "the private line and both of Aster's lines, in each conversation")
    }

    /// S1023 fix privacy#3 (the backfill follows the live window): a "remember privately" turn split in two. The wearer's
    /// "on Monday" is clear, as live writes it; Aster's echo after it is `[private]`, within the 60 s window after the
    /// private line; the next turn, past the window, is clear. In an archive transcript and a History-only conversation.
    func testAstersEchoOfASplitPrivateTurnIsPrivateInArchiveAndHistoryConversations() throws {
        let echo = "Okay, I'll keep your Monday lawyer appointment private."
        let said = "remember privately that I'm seeing a lawyer"
        let (t, historyOnly) = archiveAndHistory([
            (true, said, 1), (true, "on Monday", 3), (false, echo, 5),
            (true, "what's the weather tomorrow", 80), (false, "Sunny and mild.", 82),
        ], privately: [said])
        run(JournalBackfill.Source(archive: [t], history: [historyOnly]))
        for (id, source) in [(t.id, "archive"), (historyOnly.id, "history")] {
            let url = try XCTUnwrap(file(id))
            let body = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            XCTAssertFalse(body.contains("lawyer"), body)
            XCTAssertFalse(body.contains("appointment"), body)
            let recs = records(url)
            XCTAssertEqual(recs.first?["source"], .string(source))
            XCTAssertEqual(recs.filter { $0["t"] == "you" }.map { $0["text"] },
                           [.string(JournalSchema.privateToken), "on Monday", "what's the weather tomorrow"], source)
            let asters = recs.filter { $0["t"] == "aster" }
            XCTAssertEqual(asters.map { $0["text"] }, [.string(JournalSchema.privateToken), "Sunny and mild."], source)
            XCTAssertEqual(asters.map { $0["private"] == .bool(true) }, [true, false], source)
            XCTAssertEqual(asters.first?["len"], .int(echo.count), source)
        }
        let started = events.named("journal_backfill").first { $0["phase"] == "started" }
        XCTAssertEqual(started?["private"], .int(4), "each private line and the echo after it")
    }

    /// S1023 fix privacy#3 (review): the archive's own mark opens the window after a private line, as the tracker's
    /// does. A wearer line the archive marked private that does not ask for privacy itself (the tracker alone leaves it
    /// clear), then a clear wearer line, then Aster's echo within 60 s: the echo is `[private]` with its length; the turn
    /// past the window is clear. Archive only: History has no marks.
    func testAnArchiveMarkedPrivateLineMakesAstersEchoPastTheNextWearerLinePrivate() throws {
        let id = UUID()
        let echo = "Got it: the spare key is under the green pot by the back door."
        run(JournalBackfill.Source(archive: [transcript(id, [
            line(true, "the spare key is under the green pot", 1, private: true), line(true, "by the back door", 3),
            line(false, echo, 5), line(true, "what's the weather tomorrow", 80), line(false, "Sunny and mild.", 82),
        ])]))
        let url = try XCTUnwrap(file(id))
        let body = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        XCTAssertFalse(body.contains("green pot"), body)
        let recs = records(url)
        XCTAssertEqual(recs.filter { $0["t"] == "you" }.map { $0["text"] },
                       [.string(JournalSchema.privateToken), "by the back door", "what's the weather tomorrow"])
        let asters = recs.filter { $0["t"] == "aster" }
        XCTAssertEqual(asters.map { $0["text"] }, [.string(JournalSchema.privateToken), "Sunny and mild."])
        XCTAssertEqual(asters.map { $0["private"] == .bool(true) }, [true, false])
        XCTAssertEqual(asters.first?["len"], .int(echo.count))
        let started = events.named("journal_backfill").first { $0["phase"] == "started" }
        XCTAssertEqual(started?["private"], .int(2), "the marked line and the echo")
    }

    /// S1023 fix privacy#3 (review): Aster's transcript often lands before the wearer's, so the private line can be stored
    /// after Aster's echo of it. As live, it privatises the Aster lines already planned in its 60 s window; an Aster line
    /// older than the window and the next turn stay clear. In an archive transcript and a History-only conversation alike.
    func testAPrivateLineStoredAfterAstersEchoPrivatisesItInArchiveAndHistoryConversations() throws {
        let echo = "Okay, I'll keep your Monday lawyer appointment private."
        let said = "remember privately that I'm seeing a lawyer on Monday"
        let (t, historyOnly) = archiveAndHistory([
            (true, "how far is the station", 1), (false, "About twelve minutes.", 3), (false, echo, 70), (true, said, 72),
            (true, "what's the weather tomorrow", 150), (false, "Sunny and mild.", 152),
        ], privately: [said])
        run(JournalBackfill.Source(archive: [t], history: [historyOnly]))
        for (id, source) in [(t.id, "archive"), (historyOnly.id, "history")] {
            let url = try XCTUnwrap(file(id))
            let body = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            XCTAssertFalse(body.contains("lawyer"), body)
            XCTAssertFalse(body.contains("Monday"), body)
            let recs = records(url)
            XCTAssertEqual(recs.first?["source"], .string(source))
            let asters = recs.filter { $0["t"] == "aster" }
            XCTAssertEqual(asters.map { $0["text"] },
                           ["About twelve minutes.", .string(JournalSchema.privateToken), "Sunny and mild."], source)
            XCTAssertEqual(asters.map { $0["private"] == .bool(true) }, [false, true, false], source)
            XCTAssertEqual(asters.first { $0["private"] == .bool(true) }?["len"], .int(echo.count), source)
        }
        let started = events.named("journal_backfill").first { $0["phase"] == "started" }
        XCTAssertEqual(started?["private"], .int(4), "each private line and the echo before it")
    }

    /// S1023 fix privacy#3 (review): a private line the wearer later forgot is left out with its turn, yet it still
    /// privatises Aster's echo stored before it in its window (live privatises before any forget), and an Aster line in
    /// the window after it, past the next wearer line, is `[private]` too; the turn past the window is clear. In an archive
    /// transcript (the line marked forgotten) and a History-only conversation (it matches the forgotten note) alike.
    func testAForgottenPrivateLineStillPrivatisesAstersLinesInItsWindowInArchiveAndHistoryConversations() throws {
        let echo = "Okay, I'll keep your Monday appointment private."
        let said = "remember privately that I'm seeing a divorce lawyer on Monday"
        let bus = "Every ten minutes from the stop by the bank."
        let (t, historyOnly) = archiveAndHistory([
            (true, "how far is the station", 1), (false, "About twelve minutes.", 3), (false, echo, 70), (true, said, 72),
            (true, "and the bus", 90), (false, bus, 92),
            (true, "what's the weather tomorrow", 150), (false, "Sunny and mild.", 152),
        ], privately: [said], forgotten: [said])
        let shapes = [MemoryExtraction.forgottenShape("Seeing a divorce lawyer on Monday")]
        XCTAssertFalse(MemoryExtraction.matchesForgotten(echo, shapes: shapes), "the echo itself is not forgotten")
        run(JournalBackfill.Source(archive: [t], forgottenShapes: shapes, history: [historyOnly]))
        for (id, source) in [(t.id, "archive"), (historyOnly.id, "history")] {
            let url = try XCTUnwrap(file(id))
            let body = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            for gone in ["lawyer", "Monday", "appointment", "ten minutes"] { XCTAssertFalse(body.contains(gone), "\(source): \(gone)") }
            let recs = records(url)
            XCTAssertEqual(recs.first?["source"], .string(source))
            XCTAssertEqual(recs.filter { $0["t"] == "you" }.map { $0["text"] },
                           ["how far is the station", "and the bus", "what's the weather tomorrow"], source)
            let asters = recs.filter { $0["t"] == "aster" }
            XCTAssertEqual(asters.map { $0["text"] }, ["About twelve minutes.", .string(JournalSchema.privateToken),
                                                       .string(JournalSchema.privateToken), "Sunny and mild."], source)
            XCTAssertEqual(asters.map { $0["len"] }, [nil, .int(echo.count), .int(bus.count), nil], source)
        }
        let started = events.named("journal_backfill").first { $0["phase"] == "started" }
        XCTAssertEqual(started?["skipped_forgotten"], .int(2), "the forgotten line, in each conversation")
        XCTAssertEqual(started?["private"], .int(4), "the echo before it and the line after it, in each conversation")
    }

    func testHistoryCardsAndSourcesJoinTheArchiveConversation() throws {
        let id = UUID()
        let t = transcript(id, [line(true, "price of a flat white at Pret", 1), line(false, "About four pounds.", 4)])
        let h = history(id, topic: "Pret prices",
                        cards: [.init(kind: "fact", summary: "£3.95 · Pret flat white", sent: true, at: t0.addingTimeInterval(3))],
                        sources: [JournalLink(title: "Pret menu", url: "https://www.pret.co.uk/menu")])
        run(JournalBackfill.Source(archive: [t], history: [h]))
        let recs = records(try XCTUnwrap(file(id)))
        XCTAssertEqual(recs.map { $0["t"]?.stringValue ?? "" }, ["header", "you", "card", "aster", "sources", "end"])
        XCTAssertEqual(recs[0]["topic"], "Pret prices")
        XCTAssertEqual(recs.first { $0["t"] == "sources" }?["links"]?.arrayValue?.first?["url"], "https://www.pret.co.uk/menu")
        XCTAssertEqual(files().count, 1, "History's copy is merged, not written twice")
    }

    func testHistoryOnlyConversationIsBackfilledWhenMemoryIsOff() throws {
        let h = history()
        run(JournalBackfill.Source(archive: nil, history: [h]), archive: false)
        let recs = records(try XCTUnwrap(file(h.id)))
        XCTAssertEqual(recs.first?["source"], "history")
        XCTAssertEqual(recs.filter { $0["t"] == "you" }.count, 1)
        let state = store.loadedState()
        XCTAssertTrue(state.backfill.historyDone)
        XCTAssertFalse(state.backfill.archiveDone, "a later archive pass can still add archive-only conversations")
    }

    /// With memory and the vault on, the History pass waits for the archive (the glue decides; the policy is pure).
    func testHistoryPassWaitsForTheArchiveWhenMemoryIsOn() {
        var x = ExperienceSettings()
        x.memoryEnabled = true
        x.flagMemoryVault = true
        XCTAssertFalse(ConversationJournalPolicy.historyOnlyBackfill(x))
        x.flagMemoryVault = false
        XCTAssertTrue(ConversationJournalPolicy.historyOnlyBackfill(x))
        x.flagMemoryVault = true
        x.memoryEnabled = false
        XCTAssertTrue(ConversationJournalPolicy.historyOnlyBackfill(x))
        // A History-only pass first, then the archive: the archive-only conversation is added, the other is not doubled.
        let shared = UUID(), archiveOnly = UUID()
        run(JournalBackfill.Source(archive: nil, history: [history(shared)]), archive: false)
        run(JournalBackfill.Source(archive: [transcript(shared, [line(true, "when is the next train", 1)]),
                                             transcript(archiveOnly, start: 100, [line(true, "older question", 101)])],
                                   history: [history(shared)]))
        XCTAssertEqual(files().count, 2)
        XCTAssertTrue(store.loadedState().finished)
    }

    func testOffRecordCurrentAndAlreadyJournaledAreSkipped() {
        let off = UUID(), current = UUID(), journaled = UUID(), fresh = UUID()
        store.begin(journaled, at: t0, context: context, offRecord: false)
        store.end(journaled, at: t0.addingTimeInterval(10))
        run(JournalBackfill.Source(archive: [transcript(off, [line(true, "a", 1)]), transcript(current, [line(true, "b", 1)]),
                                             transcript(journaled, [line(true, "c", 1)]), transcript(fresh, [line(true, "d", 1)])],
                                   archiveOffRecord: [off], currentId: current))
        XCTAssertNil(file(off))
        XCTAssertNil(file(current))
        XCTAssertEqual(records(file(journaled)!).first?["source"], "live", "never overwritten")
        XCTAssertNotNil(file(fresh))
        let started = events.named("journal_backfill").first { $0["phase"] == "started" }
        XCTAssertEqual(started?["off_record"], .int(1))
        XCTAssertEqual(started?["current"], .int(1))
        XCTAssertEqual(started?["existing"], .int(1))
        XCTAssertEqual(started?["conversations"], .int(1))
    }

    func testInterruptedBackfillResumesWithoutDuplicates() throws {
        let a = UUID(), b = UUID()
        let source = JournalBackfill.Source(archive: [transcript(a, [line(true, "first", 1)]),
                                                      transcript(b, start: 100, [line(true, "second", 101)])])
        // The second file cannot be written this launch: the pass is not marked finished.
        fs.failReplace = [JournalFileName.make(started: t0.addingTimeInterval(100), id: b)]
        run(source)
        XCTAssertNotNil(file(a))
        XCTAssertNil(file(b))
        XCTAssertFalse(store.loadedState().backfill.archiveDone)
        XCTAssertEqual(store.loadedState().backfill.done, [a])
        // The next launch: a new store over the same folder resumes.
        fs.failReplace = []
        events = JournalEventLog()
        let next = makeStore()
        run(source, on: next)
        XCTAssertNotNil(file(b))
        XCTAssertEqual(files().count, 2, "no duplicate of the first")
        XCTAssertTrue(next.loadedState().backfill.archiveDone)
        next.drain()
    }

    func testFinishedBackfillNeverRunsAgainEvenAfterAWipe() {
        let a = UUID()
        run(JournalBackfill.Source(archive: [transcript(a, [line(true, "first", 1)])]))
        XCTAssertNotNil(file(a))
        store.delete(nil)
        store.drain()
        events = JournalEventLog()
        let next = makeStore()
        run(JournalBackfill.Source(archive: [transcript(a, [line(true, "first", 1)])]), on: next)
        XCTAssertNil(file(a), "Clear all: deleted conversations are never resurrected")
        XCTAssertTrue(events.named("journal_backfill").isEmpty)
        next.drain()
    }

    func testBackfillLogsCountsOnly() throws {
        let a = UUID()
        run(JournalBackfill.Source(archive: [transcript(a, [line(true, "a distinctive fixture sentence about otters", 1)])]))
        let logged = events.events.filter { $0.0 == "journal_backfill" }
        XCTAssertEqual(logged.map { $0.1["phase"] }, ["started", "done"])
        for (_, data) in logged {
            let text = JSONValue.object(data).encodedString()
            XCTAssertFalse(text.contains("otters"), text)
        }
        XCTAssertEqual(logged.last?.1["written"], .int(1))
    }

    // MARK: Critique C10

    /// (b) A History delete that lands while the pass runs is applied to every later block.
    func testDeleteDuringBackfillIsNotResurrected() {
        let ids = (0..<20).map { _ in UUID() }
        let source = JournalBackfill.Source(archive: ids.enumerated().map { i, id in
            transcript(id, start: Double(i) * 100, [line(true, "question \(i)", Double(i) * 100 + 1)])
        })
        store.backfill(archiveAvailable: true, context: context) { source }
        store.delete([ids[19]])
        store.offRecord(ids[18], source: "history")
        for _ in 0..<60 { store.drain() }
        XCTAssertNil(file(ids[19]), "deleted during the pass")
        XCTAssertNil(file(ids[18]), "taken off the record during the pass")
        XCTAssertNotNil(file(ids[0]))
    }

    /// (b) A note forgotten while the pass runs is applied to the blocks still to come.
    func testForgetDuringBackfillIsApplied() throws {
        let ids = (0..<10).map { _ in UUID() }
        let source = JournalBackfill.Source(archive: ids.enumerated().map { i, id in
            transcript(id, start: Double(i) * 100, [line(true, "my bike lock is the blue one by the gate", Double(i) * 100 + 1)])
        })
        store.backfill(archiveAvailable: true, context: context) { source }
        store.forgetNote("Bike lock is the blue one by the gate")
        for _ in 0..<40 { store.drain() }
        for id in ids {
            let url = try XCTUnwrap(file(id))
            XCTAssertFalse(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("blue one"), url.lastPathComponent)
        }
    }

    /// (c) The archive unlocks twice per launch: one pass.
    func testSecondUnlockDoesNotStartASecondPass() {
        let a = UUID()
        let source = JournalBackfill.Source(archive: [transcript(a, [line(true, "first", 1)])])
        store.backfill(archiveAvailable: true, context: context) { source }
        store.backfill(archiveAvailable: true, context: context) { source }
        for _ in 0..<10 { store.drain() }
        XCTAssertEqual(events.named("journal_backfill").filter { $0["phase"] == "started" }.count, 1)
        XCTAssertEqual(files().count, 1)
    }

    func testDeletedIdsAreRememberedAcrossLaunchesWhileTheBackfillIsUnfinished() {
        let a = UUID()
        store.delete([a])
        store.drain()
        XCTAssertEqual(store.loadedState().deleted, [a])
        events = JournalEventLog()
        let next = makeStore()
        run(JournalBackfill.Source(archive: [transcript(a, [line(true, "first", 1)])]), on: next)
        XCTAssertNil(file(a))
        next.drain()
    }
}
