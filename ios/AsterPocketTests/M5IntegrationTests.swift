// Patch M5 Step 6 (integrator): the pure glue between the packages (`Memory/Logic/ImportPageWiring.swift`) and the
// context-key rule the wiring relies on. Device and screen wiring is checked by the simulator smoke (PATCH_M5_NOTES).

import XCTest

final class M5IntegrationTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    private let now = ISO8601DateFormatter().date(from: "2026-10-05T08:00:00Z")!   // Mon 5 Oct 2026, 09:00 London

    private func doc(_ title: String, summary: String? = nil, kindGuess: String? = nil, at: Date? = nil) -> MemoryDocument {
        let t = at ?? now
        return MemoryDocument(id: UUID(), importOrigin: ImportOrigin.share, kind: .image, title: title, kindGuess: kindGuess,
                              summary: summary, createdAt: t, updatedAt: t, mime: nil, pageCount: nil, sha256: "ab", thumbId: nil,
                              textPartIds: [], scheduleSetId: nil, factIds: [], status: .done, statusLine: nil, attempts: 0,
                              lastAttemptAt: nil, originalStored: false, url: nil)
    }

    private func entry(_ weekday: Int, _ start: String, _ end: String, _ title: String, weeks: [ClosedRange<Int>]? = nil) -> ScheduleEntry {
        ScheduleEntry(id: UUID(), weekday: weekday, start: start, end: end, title: title, shortTitle: nil, kind: nil, location: "B12",
                      notes: nil, group: nil, weeks: weeks, weeksText: nil, cycleSlot: nil, dateRanges: nil, dates: nil,
                      timePrinted: true, check: false, checkReason: nil, latestNoteId: nil, edited: false, agreement: .both)
    }

    private func set(status: ScheduleSetStatus = .active, validTo: String? = "2026-12-11",
                     source: ValidToSource = .printed) -> ScheduleSet {
        ScheduleSet(id: UUID(), label: "Autumn", kind: .classes, timezone: "Europe/London", validFrom: "2026-09-28", validTo: validTo,
                    validToSource: source, week1Monday: "2026-09-28", anchored: true, cycle: nil, exceptDates: [],
                    hasParallel: false, hiddenGroups: [], documentIds: [], importOrigin: ImportOrigin.share, status: status,
                    replacedBy: nil, replacedAt: nil, weekdayCoverage: [1, 2, 3, 4, 5], truncated: false,
                    createdAt: now, updatedAt: now)
    }

    // MARK: recall scope: documents

    func testDocumentSearchMatchesTextAndRanksByWordsThenNewest() {
        let exam = doc("Exam letter", summary: "Exam on 12 Jan")
        let older = doc("Room list", at: now.addingTimeInterval(-86_400))
        let other = doc("Gym card")
        let texts: [UUID: String] = [exam.id: "Your discrete maths exam is in Harland N0.01 on 12 January.",
                                     older.id: "Discrete maths moves to room 1.12 from week 3.",
                                     other.id: "Membership 4471"]
        let hits = MemoryDocumentSearch.hits("what did the letter say about the discrete maths exam", limit: 5,
                                             documents: [older, other, exam], text: { texts[$0] })
        XCTAssertEqual(hits.map(\.docId), [exam.id, older.id])
        XCTAssertTrue(hits[0].snippet.contains("exam"))
        XCTAssertLessThanOrEqual(hits[0].snippet.count, MemoryDocumentHit.snippetChars + 2)
        XCTAssertTrue(MemoryDocumentSearch.hits("what about it", limit: 5, documents: [exam], text: { texts[$0] }).isEmpty,
                      "stop words alone never match")
        XCTAssertTrue(MemoryDocumentSearch.hits("exam", limit: 0, documents: [exam], text: { texts[$0] }).isEmpty)
    }

    func testDocumentSearchFallsBackToTitleAndSummary() {
        let d = doc("Gym timetable", summary: "Spin classes Tuesday")
        let hits = MemoryDocumentSearch.hits("spin", limit: 3, documents: [d], text: { _ in nil })
        XCTAssertEqual(hits.first?.snippet, "Spin classes Tuesday")
    }

    // MARK: Crash fix (24 Oct): the snippet is cut with the text's own positions

    /// The match was counted in characters of `text.lowercased()` and used as a position in the text. "Ⓜ" (an emoji) +
    /// ZWJ + emoji is one character, but its lowercase "ⓜ" is not an emoji and the sequence splits in two, so enough of
    /// them before the match read past the end ("Index out of range"). A shared document can hold any text.
    func testDocumentSnippetNeverTrapsWhenTheLowercaseHasMoreCharacters() {
        let text = String(repeating: "Ⓜ\u{200D}👍 ", count: 300) + "Your exam is in Harland"
        let snippet = MemoryDocumentSearch.snippet(text, words: ["exam"])
        XCTAssertTrue(snippet?.hasSuffix("Your exam is in Harland") == true, snippet ?? "nil")
        let letter = doc("Exam letter")
        let hits = MemoryDocumentSearch.hits("what did the letter say about the exam", limit: 3, documents: [letter], text: { _ in text })
        XCTAssertEqual(hits.map(\.docId), [letter.id])
        XCTAssertTrue(hits.first?.snippet.contains("exam is in Harland") == true)
    }

    /// Ordinary documents give exactly the snippet they gave before the fix (these also pass on the old code): a match in
    /// capitals, after "İ", deep in a long text (cut at words, marked "…"), no match.
    func testDocumentSnippetOfOrdinaryTextIsUnchanged() {
        XCTAssertEqual(MemoryDocumentSearch.snippet("Your discrete maths EXAM is in Harland N0.01 on 12 January.\nBring your student card.",
                                                   words: ["exam"]),
                       "Your discrete maths EXAM is in Harland N0.01 on 12 January. Bring your student card.")
        XCTAssertEqual(MemoryDocumentSearch.snippet("İstanbul office: the Exam timetable is on the wall.", words: ["exam", "timetable"]),
                       "İstanbul office: the Exam timetable is on the wall.")
        let long = String(repeating: "filler ", count: 100) + "Exam in Harland" + String(repeating: " filler", count: 100)
        XCTAssertEqual(MemoryDocumentSearch.snippet(long, words: ["exam"]),
                       "\u{2026}" + String(repeating: "filler ", count: 10) + "Exam in Harland" + String(repeating: " filler", count: 16)
                           + " fi\u{2026}")
        XCTAssertNil(MemoryDocumentSearch.snippet("Nothing here.", words: ["exam"]))
    }

    // MARK: week grid and .ics export (P3 resolver -> P2 types)

    func testWeekMappingUsesTheResolverWeeksAndTheSetZone() {
        let s = set()
        let weeks1to2 = entry(2, "10:00", "11:00", "Lab", weeks: [1...2])
        let everyWeek = entry(4, "14:00", "15:00", "Seminar")
        let snap = ScheduleSnapshot(sets: [s], entries: [s.id: [weeks1to2, everyWeek]])
        // Week 2 (Mon 5 Oct) has both; week 3 (Mon 12 Oct) only the seminar.
        let w2 = ImportWeekMapping.week(snapshot: snap, setId: s.id, monday: now)
        XCTAssertEqual(w2.map(\.title).sorted(), ["Lab", "Seminar"])
        XCTAssertEqual(w2.first { $0.title == "Lab" }?.weekday, 2)
        XCTAssertEqual(w2.first { $0.title == "Lab" }?.start, "10:00")
        let w3 = ImportWeekMapping.week(snapshot: snap, setId: s.id, monday: now.addingTimeInterval(7 * 86_400))
        XCTAssertEqual(w3.map(\.title), ["Seminar"])
    }

    func testWeekMappingShowsAReplacedSetsOwnEntries() {
        let old = set(status: .replaced)
        let new = set()
        let snap = ScheduleSnapshot(sets: [old, new], entries: [old.id: [entry(1, "09:00", "10:00", "Old lecture")],
                                                               new.id: [entry(1, "09:00", "10:00", "New lecture")]])
        XCTAssertEqual(ImportWeekMapping.week(snapshot: snap, setId: old.id, monday: now).map(\.title), ["Old lecture"])
        XCTAssertEqual(ImportWeekMapping.week(snapshot: snap, setId: new.id, monday: now).map(\.title), ["New lecture"])
    }

    func testExportEventsCoverTheWeeksAskedAndOnlyActiveSets() {
        let s = set(validTo: "2027-06-30")
        let snap = ScheduleSnapshot(sets: [s, set(status: .replaced)], entries: [s.id: [entry(3, "12:00", "13:00", "Maths")]])
        let events = ImportWeekMapping.exportEvents(snapshot: snap, start: now, weeks: MemoryImportCopy.exportWeeks, zone: london)
        XCTAssertEqual(events.count, 16)
        XCTAssertEqual(Set(events.map(\.uid)).count, 16, "one uid per occurrence")
        XCTAssertTrue(events.allSatisfy { $0.title == "Maths" && $0.end.timeIntervalSince($0.start) == 3600 })
    }

    func testClearedEndDateKeepsTheSixteenWeekCap() {
        var s = set(validTo: nil, source: .cap)
        s = ImportWeekMapping.cappedIfOpen(s)
        XCTAssertEqual(s.validTo, "2027-01-25", "import day (5 Oct 2026) + 16 weeks")
        let printed = set(validTo: "2026-12-11")
        XCTAssertEqual(ImportWeekMapping.cappedIfOpen(printed), printed)
    }

    // MARK: context key (SPEC §5.4 freshness)

    func testContextKeyMovesWithTheScheduleLineEvenWhenTheBudgetDropsIt() {
        var c = ConversationContext(now: now, timeZone: london, unitsLine: "Units: °C, £, miles, 24 h.", nearCity: nil,
                                    lensLine: "Lens: on.", micLine: nil, lensShows: nil, pending: nil,
                                    memoryLines: Array(repeating: "m_1 \"" + String(repeating: "x", count: 58) + "\"", count: 8),
                                    background: nil, modeLine: "answer when addressed")
        c.scheduleLine = "Schedule: next Mon 10:00-11:00 Lab, B12."
        let a = c.changeKey()
        c.scheduleLine = "Schedule: next Mon 14:00-15:00 Seminar, B12."
        XCTAssertNotEqual(a, c.changeKey())
        XCTAssertLessThanOrEqual(ConversationContext.estimateTokens(c.render()), ConversationContext.tokenBudget)
    }
}
