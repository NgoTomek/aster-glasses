// Build A voice memo policy (docs/BUILD_A_PLAN.md §5 package M): segmenting, the cap, the start
// refusals, the voice stop phrases and detector, the transcript join, the level meter, the capture
// tap, transcript slicing for the vault, memo search and the recall card. Synthetic data only;
// nothing here is a glasses or HFP measurement.

import XCTest

final class MemoPolicyTests: XCTestCase {
    // MARK: Lens state, segments, cap

    func testLensStateOnlyWhileRecordingAndNearLimitInTheLastMinute() {
        XCTAssertNil(MemoPolicy.lensState(.idle, now: 10))
        XCTAssertNil(MemoPolicy.lensState(.processing, now: 10))
        XCTAssertNil(MemoPolicy.lensState(.saved(id: "x", todos: 1), now: 10))
        XCTAssertEqual(MemoPolicy.lensState(.recording(since: 100), now: 160), MemoLensState(since: 100, nearLimit: false))
        XCTAssertEqual(MemoPolicy.lensState(.recording(since: 100), now: 100 + 29 * 60 + 1)?.nearLimit, true)
    }

    func testSegmentsAreSixtySecondsAndTheCapIsThirtyMinutes() {
        XCTAssertFalse(MemoPolicy.segmentDue(segmentSeconds: 59.9))
        XCTAssertTrue(MemoPolicy.segmentDue(segmentSeconds: 60))
        XCTAssertFalse(MemoPolicy.limitReached(elapsed: 1799))
        XCTAssertTrue(MemoPolicy.limitReached(elapsed: 1800))
    }

    func testStartRefusalsInOrder() {
        func refusal(enabled: Bool = true, phase: MemoPhase = .idle, live: Bool = true, hfp: Bool = true,
                     speechPath: Bool = true, paired: Bool = true, vault: Bool = true) -> MemoPolicy.StartRefusal? {
            MemoPolicy.startRefusal(enabled: enabled, phase: phase, sessionLive: live, glassesHFP: hfp,
                                    speechPath: speechPath, paired: paired, vaultReady: vault)
        }
        XCTAssertNil(refusal())
        XCTAssertNil(refusal(phase: .saved(id: "a", todos: 0)), "a saved memo does not block the next one")
        XCTAssertEqual(refusal(enabled: false), .memoOff)
        XCTAssertEqual(refusal(phase: .recording(since: 1)), .alreadyRecording)
        XCTAssertEqual(refusal(phase: .processing), .busy)
        XCTAssertEqual(refusal(live: false), .noSession)
        XCTAssertEqual(refusal(hfp: false), .noGlassesRoute, "never the phone mic")
        XCTAssertEqual(refusal(speechPath: false), .noSpeechPath)
        XCTAssertEqual(refusal(paired: false), .notPaired)
        XCTAssertEqual(refusal(vault: false), .vaultUnavailable)
    }

    /// Wipe fixes (fix-up, the skeptic's should-fix): inside Forget everything's 30 s Undo window a memo never starts (its
    /// words, spoken after he tapped, would be refused when the window ended). Its own refusal comes after every other fact,
    /// so a vault that is not open still says so first, and it has an honest line, spoken on the phone and given to the model
    /// as `say`. What it does end to end is MemoEndToEndTests'.
    func testForgetEverythingsWindowRefusesAStartWithAnHonestLine() {
        func refusal(enabled: Bool = true, vault: Bool = true, window: Bool) -> MemoPolicy.StartRefusal? {
            MemoPolicy.startRefusal(enabled: enabled, phase: .idle, sessionLive: true, glassesHFP: true, speechPath: true,
                                    paired: true, vaultReady: vault, forgetEverythingPending: window)
        }
        XCTAssertNil(refusal(window: false))
        XCTAssertEqual(refusal(window: true), .forgetEverythingPending)
        XCTAssertEqual(refusal(enabled: false, window: true), .memoOff, "every other fact first")
        XCTAssertEqual(refusal(vault: false, window: true), .vaultUnavailable, "a vault that is not open says so first")
        let line = "I can't record yet: Forget everything is still running on the phone."
        XCTAssertEqual(MemoPolicy.spokenLine(.forgetEverythingPending, memoryEnabled: true), line)
        XCTAssertEqual(MemoPolicy.spokenLine(.forgetEverythingPending, memoryEnabled: false), line)
        let out = MemoPolicy.toolOutput(refusal: .forgetEverythingPending, memoryEnabled: true)
        XCTAssertEqual(out["status"]?.stringValue, "refused")
        XCTAssertEqual(out["error"]?.stringValue, "forget_everything_pending")
        XCTAssertEqual(out["say"]?.stringValue, line)
        XCTAssertFalse(ToolOutcome.ok(out), "never logged as a success")
        XCTAssertFalse(out.encodedString().contains("\"recording\""))
    }

    // MARK: Voice stop

    func testStopPhrasesAtTheEndOnly() {
        XCTAssertTrue(MemoPolicy.endsWithStopPhrase("and that's the plan. Stop recording."))
        XCTAssertTrue(MemoPolicy.endsWithStopPhrase("ok Aster, stop"))
        XCTAssertTrue(MemoPolicy.endsWithStopPhrase("end the recording"))
        XCTAssertFalse(MemoPolicy.endsWithStopPhrase("I need to stop recording expenses by hand"))
        XCTAssertFalse(MemoPolicy.endsWithStopPhrase("stop"))
        XCTAssertFalse(MemoPolicy.endsWithStopPhrase(""))
    }

    func testStopDetectorNeedsThePhraseToStayLast() {
        var d = MemoStopDetector(settleSeconds: 1)
        d.heard("we should stop recording", at: 10)
        XCTAssertFalse(d.shouldStop(at: 10.5))
        d.heard("we should stop recording expenses by hand", at: 10.6)
        XCTAssertFalse(d.shouldStop(at: 12), "more words after the phrase: not a stop")
        d.heard("ok that's it, Aster, stop recording", at: 20)
        XCTAssertFalse(d.shouldStop(at: 20.4))
        XCTAssertTrue(d.shouldStop(at: 21.1))
        d.reset()
        XCTAssertFalse(d.shouldStop(at: 30))
        d.heard("stop recording", at: 31)
        XCTAssertTrue(d.shouldStop(at: 31.1, final: true), "a final result stops at once")
    }

    // MARK: Transcript

    func testJoinKeepsOrderMarksGapsAndTrimsTheStopPhrase() {
        let texts: [Int: String?] = [0: "First part.", 1: nil, 2: "Third part. Aster, stop recording."]
        XCTAssertEqual(MemoPolicy.joinTranscript(texts, count: 3), "First part. [gap] Third part.")
        XCTAssertEqual(MemoPolicy.joinTranscript([0: "a", 2: "b"], count: 4), "a [gap] b [gap]", "missing segments are gaps")
        let ok: [Int: String?] = [0: "Buy milk and call Sam.", 1: "That's all. OK Aster, stop recording"]
        XCTAssertEqual(MemoPolicy.joinTranscript(ok, count: 2), "Buy milk and call Sam. That's all.")
        XCTAssertTrue(MemoPolicy.isEmptyTranscript("[gap] [gap]"))
        XCTAssertTrue(MemoPolicy.isEmptyTranscript(" . "))
        XCTAssertFalse(MemoPolicy.isEmptyTranscript("[gap] hello"))
        let long: [Int: String?] = [0: String(repeating: "a", count: 50_000)]
        XCTAssertEqual(MemoPolicy.joinTranscript(long, count: 1).count, MemoLimits.maxTranscriptChars)
    }

    func testFallbackTitleIsTheFirstWords() {
        XCTAssertEqual(MemoPolicy.fallbackTitle(transcript: "[gap] Call the plumber about the leak tomorrow morning please"),
                       "Call the plumber about the leak")
        XCTAssertEqual(MemoPolicy.fallbackTitle(transcript: "[gap]"), "Voice memo")
    }

    func testSessionCleanStripsMarkdownAndCaps() {
        XCTAssertEqual(MemoSession.clean("**Call** the `plumber`\n- today", limit: 80), "Call the plumber - today")
        XCTAssertEqual(MemoSession.clean("- Buy milk", limit: 80), "Buy milk")
        XCTAssertEqual(MemoSession.clean(String(repeating: "x", count: 100), limit: 60).count, 60)
    }

    func testWhenAndDurationWording() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/London")!
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        XCTAssertTrue(MemoPolicy.whenText(now.addingTimeInterval(-600), now: now, calendar: cal).hasPrefix("today "))
        XCTAssertTrue(MemoPolicy.whenText(now.addingTimeInterval(-86_400), now: now, calendar: cal).hasPrefix("yesterday "))
        XCTAssertFalse(MemoPolicy.whenText(now.addingTimeInterval(-5 * 86_400), now: now, calendar: cal).hasPrefix("today"))
        XCTAssertEqual(MemoPolicy.durationText(45), "45 s")
        XCTAssertEqual(MemoPolicy.durationText(125), "2 min")
        XCTAssertEqual(MemoPolicy.durationText(3900), "1 h 5 min")
    }

    // MARK: Levels

    private func tone(amplitude: Double, seconds: Double, rate: Double = 16_000) -> [Int16] {
        (0..<Int(seconds * rate)).map { Int16(amplitude * 32767 * sin(Double($0) * 2 * .pi * 220 / rate)) }
    }

    func testLevelMeterWindowsAndQuietSpeechShare() {
        var meter = MemoLevelMeter()
        meter.add(tone(amplitude: 0.0003, seconds: 4), sampleRate: 16_000)   // floor ~ -73 dBFS
        meter.add(tone(amplitude: 0.3, seconds: 6), sampleRate: 16_000)      // wearer ~ -13 dBFS
        meter.add(tone(amplitude: 0.02, seconds: 3), sampleRate: 16_000)     // ~ -37 dBFS: 24 dB below
        let stats = try? XCTUnwrap(meter.stats())
        XCTAssertEqual(stats?.windows, 13)
        XCTAssertEqual(stats?.voicedMedian ?? 0, -13.5, accuracy: 1)
        XCTAssertEqual(stats?.quietSpeechShare ?? 0, 3.0 / 9.0, accuracy: 0.01)
        XCTAssertLessThan(stats?.p10 ?? 0, -60)
        XCTAssertNil(MemoLevelMeter().stats(), "no full window, no stats")
    }

    func testLevelMeterDropsAPartialWindowOnARateChange() {
        var meter = MemoLevelMeter()
        meter.add(tone(amplitude: 0.1, seconds: 0.5, rate: 8_000), sampleRate: 8_000)
        meter.add(tone(amplitude: 0.1, seconds: 1, rate: 16_000), sampleRate: 16_000)
        XCTAssertEqual(meter.windows.count, 1)
    }

    // MARK: Capture tap

    func testTapBufferDrainsInOrderAndCountsDrops() {
        let tap = MemoTapBuffer(capacity: 4)
        var a: [Int16] = [1, 2, 3]
        XCTAssertTrue(tap.write(&a, count: 3, sampleRate: 16_000))
        var b: [Int16] = [4, 5, 6]
        tap.write(&b, count: 3, sampleRate: 16_000)
        let first = tap.drain()
        XCTAssertEqual(first.samples, [3, 4, 5, 6], "a full buffer drops the oldest")
        XCTAssertEqual(first.dropped, 2)
        XCTAssertEqual(first.sampleRate, 16_000)
        XCTAssertEqual(tap.drain().samples, [])
        var c: [Int16] = [7, 8]
        tap.write(&c, count: 2, sampleRate: 16_000)
        var d: [Int16] = [9]
        tap.write(&d, count: 1, sampleRate: 8_000)
        let afterRate = tap.drain()
        XCTAssertEqual(afterRate.samples, [9], "a rate change drops what was buffered at the old rate")
        XCTAssertEqual(afterRate.sampleRate, 8_000)
        XCTAssertEqual(afterRate.dropped, 2)
    }

    // MARK: Vault slicing

    func testTranscriptSlicesFitTheBlobBudget() {
        let text = String(repeating: "Ünïcode “quotes” and \"plain\" words / ", count: 900)
        let slices = MemoTranscriptPart.slices(text)
        XCTAssertGreaterThan(slices.count, 1)
        XCTAssertEqual(slices.joined(), text)
        for s in slices {
            let escaped = s.reduce(0) { $0 + MemoTranscriptPart.escapedSize($1) }
            XCTAssertLessThanOrEqual(escaped, MemoTranscriptPart.textBudgetBytes)
        }
        XCTAssertEqual(MemoTranscriptPart.slices(""), [])
    }

    // MARK: Search and recall card

    private func memo(_ title: String, summary: String = "", todos: [String] = [], transcript: String = "",
                      at: Double = 1_790_000_000) -> VoiceMemo {
        VoiceMemo(id: UUID().uuidString, createdAt: Date(timeIntervalSince1970: at), durationSeconds: 120, title: title,
                  summary: summary, todos: todos, transcript: transcript, levels: nil)
    }

    func testSearchFindsByTitleSummaryTodosAndTranscript() {
        let budget = memo("Budget review with Sam", summary: "Agreed to cut travel.", todos: ["Email Sam the sheet"],
                          transcript: "we looked at the quarterly numbers", at: 1_790_000_000)
        let garden = memo("Garden plans", summary: "Plant tulips in October.", todos: ["Buy bulbs"],
                          transcript: "the shed needs paint", at: 1_790_001_000)
        let memos = [budget, garden]
        XCTAssertEqual(MemoSearch.matches(memos, query: "what did we say about the budget").first?.title, "Budget review with Sam")
        XCTAssertEqual(MemoSearch.matches(memos, query: "memo about the shed").first?.title, "Garden plans")
        XCTAssertEqual(MemoSearch.matches(memos, query: "what were my to-dos from that memo").first?.title, "Garden plans",
                       "a memo-only question returns the latest memo")
        XCTAssertTrue(MemoSearch.matches(memos, query: "what's my locker code").isEmpty)
        XCTAssertTrue(MemoSearch.matches(memos, query: "paint").isEmpty, "one transcript hit without a memo word is too weak")
        XCTAssertTrue(MemoSearch.matches([], query: "memo").isEmpty)
    }

    func testRecallCardShowsTodosWhenAskedElseTheSummary() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let m = memo("Budget review with Sam", summary: "Agreed to cut travel by a fifth and revisit in November.",
                     todos: ["Email Sam the sheet", "Book the November review"])
        let now = m.createdAt.addingTimeInterval(3600)
        guard case .list(let topic, _, let items) = MemoRecall.card(m, query: "what are my to-dos", now: now, calendar: cal) else {
            return XCTFail("to-dos card")
        }
        XCTAssertLessThanOrEqual(topic.count, LensBudget.listTopic)
        XCTAssertEqual(items.count, 2)
        guard case .answer(let hero, let lines, let provenance) = MemoRecall.card(m, query: "the budget memo", now: now, calendar: cal) else {
            return XCTFail("summary card")
        }
        XCTAssertLessThanOrEqual(hero.count, LensBudget.title)
        XCTAssertLessThanOrEqual(lines.count, LensBudget.maxLines)
        XCTAssertTrue(lines.allSatisfy { $0.count <= LensBudget.line })
        XCTAssertTrue(provenance?.text.hasPrefix("Memo · today") == true)
        let item = MemoRecall.item(m, query: "the budget memo", now: now, calendar: cal)
        XCTAssertEqual(item["kind"]?.stringValue, "memo")
        XCTAssertEqual(item["todos"]?.arrayValue?.count, 2)
        XCTAssertTrue(item["memo_id"]?.stringValue?.hasPrefix("memo_") == true)
    }

    func testExcerptAroundTheFirstContentWord() {
        let transcript = String(repeating: "filler ", count: 200) + "the plumber comes on Tuesday" + String(repeating: " filler", count: 200)
        let excerpt = MemoRecall.excerpt(transcript, query: "when is the plumber coming", limit: 80)
        XCTAssertTrue(excerpt?.contains("plumber") == true)
        XCTAssertLessThanOrEqual(excerpt?.count ?? 0, 80)
        XCTAssertNil(MemoRecall.excerpt(transcript, query: "memo"))
    }

    // MARK: Crash fix (24 Oct): the excerpt is cut with the transcript's own positions

    /// The hit was counted in characters of `transcript.lowercased()` and used as a position in the transcript. A
    /// lowercase can hold MORE characters: "Ⓜ" (an emoji) + ZWJ + emoji is one character, but its lowercase "ⓜ" is not an
    /// emoji and the sequence splits in two. Enough of them before the hit put the start past the end and trapped ("Range
    /// requires lowerBound <= upperBound") on a memo recall.
    func testExcerptNeverTrapsWhenTheLowercaseHasMoreCharacters() {
        let transcript = String(repeating: "Ⓜ\u{200D}👍 ", count: 300) + "the plumber comes on Tuesday"
        let excerpt = MemoRecall.excerpt(transcript, query: "when is the plumber coming")
        XCTAssertTrue(excerpt?.hasSuffix("the plumber comes on Tuesday") == true, excerpt ?? "nil")
        XCTAssertLessThanOrEqual(excerpt?.count ?? 0, 400)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let m = memo("Plumber visit", transcript: transcript)
        let item = MemoRecall.item(m, query: "when is the plumber coming", now: m.createdAt, calendar: cal)
        XCTAssertTrue(item["excerpt"]?.stringValue?.contains("plumber comes on Tuesday") == true)
    }

    /// Ordinary transcripts give exactly the excerpt they gave before the fix (these also pass on the old code): a hit in
    /// capitals, a hit after accents, after "İ", deep in a long transcript.
    func testExcerptOfOrdinaryTranscriptsIsUnchanged() {
        XCTAssertEqual(MemoRecall.excerpt("We talked about the budget. The PLUMBER comes on Tuesday at 9, and the Dentist is on Friday.",
                                          query: "plumber", limit: 40), "out the budget. The PLUMBER comes on Tue")
        XCTAssertEqual(MemoRecall.excerpt("Café meeting with Zoë. Remember the Budget review on Monday.",
                                          query: "when is the budget review", limit: 30), ". Remember the Budget review o")
        XCTAssertEqual(MemoRecall.excerpt("İstanbul trip notes. The plumber comes on Tuesday.", query: "plumber", limit: 30),
                       "rip notes. The plumber comes o")
        let long = String(repeating: "filler ", count: 60) + "the Plumber comes on Tuesday" + String(repeating: " filler", count: 60)
        XCTAssertEqual(MemoRecall.excerpt(long, query: "plumber", limit: 80),
                       "filler filler filler filler filler the Plumber comes on Tuesday filler filler f")
    }
}
