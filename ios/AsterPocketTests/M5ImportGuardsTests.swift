// Patch M5 P5 acceptance tests (docs/memory-import-m5/SPEC.md rev 2 §4.4-§4.6; T4 and the read -> set step).
// The reader outputs here are hand-made in the server's readable shape (R1 recordings replace them in Step 6); the
// OCR text is the invented v1 timetable's printed text. Nothing here calls a provider.

import XCTest

final class M5ImportGuardsTests: XCTestCase {
    /// What accurate OCR reads off timetable_v1.png (invented; times printed in every block).
    private let ocr = """
    Northbridge University · School of Computer Science · Autumn term 2026 timetable
    Week 1 begins Monday 28 September 2026
    Monday Tuesday Wednesday Thursday Friday
    Algorithms and Data Structures 09:00-11:00 Harland Building S2.01 Weeks 1-5, 7-11
    Computer Systems 10:00-12:00 Mercer Hall 1.70
    Discrete Mathematics 9:00-10:00 Quay Building S-2.18
    Discrete Mathematics Seminar 12:00-13:00 Mercer Hall 2.40
    Machine Learning Lab 10am-11am Harland Building 6.01
    Student no.
    20481234
    """

    private func read(_ title: String, _ weekday: Int, _ start: String, _ end: String, agreement: EntryAgreement = .both,
                      printed: Bool = true, weeks: String? = "1-5,7-11", room: String? = nil,
                      alternatives: [ImportReadAlternative]? = nil) -> ImportReadEntry {
        ImportReadEntry(weekday: weekday, start: start, end: end, title: title, shortTitle: nil, kind: "Lecture", location: room,
                        group: nil, weeks: weeks, cycleSlot: nil, dateRanges: nil, dates: nil, timePrinted: printed, evidence: nil,
                        agreement: agreement, alternatives: alternatives, notes: nil)
    }

    // MARK: T4

    func testT4BothReadersKeptUnhedged() {
        let out = MemoryImportGuards.accept([read("Algorithms and Data Structures", 1, "09:00", "11:00")], ocrText: ocr)
        XCTAssertEqual(out.kept.count, 1)
        XCTAssertFalse(out.kept[0].check)
        XCTAssertEqual(out.kept[0].weeks, [1...5, 7...11])
        XCTAssertEqual(out.dropped, 0)
    }

    func testT4SingleGroundedKeptAsSingle() {
        let out = MemoryImportGuards.accept([read("Discrete Mathematics", 3, "09:00", "10:00", agreement: .first)], ocrText: ocr)
        XCTAssertEqual(out.kept.count, 1)
        XCTAssertTrue(out.kept[0].check)
        XCTAssertEqual(out.kept[0].checkReason, .single)
        // "10am-11am" grounds 10:00 and 11:00.
        let am = MemoryImportGuards.accept([read("Machine Learning Lab", 5, "10:00", "11:00", agreement: .second)], ocrText: ocr)
        XCTAssertEqual(am.kept.first?.checkReason, .single)
    }

    func testT4SingleUngroundedDropped() {
        let entries = [
            read("Quantum Basket Weaving", 2, "16:00", "17:00", agreement: .first),        // title and time absent
            read("Computer Systems", 2, "10:30", "12:00", agreement: .second),             // 10:30 not printed
            read("Computer Systems", 2, "10:00", "12:00"),
        ]
        let out = MemoryImportGuards.accept(entries, ocrText: ocr)
        XCTAssertEqual(out.kept.map(\.start), ["10:00"])
        XCTAssertEqual(out.dropped, 2)
        XCTAssertEqual(out.total, 3)
        XCTAssertTrue(out.tooManyDropped)
    }

    func testT4TitleDisagreementOCRGroundedCandidateWins() {
        let alt = [ImportReadAlternative(title: "Discrete Mathematics Seminar", location: nil)]
        let out = MemoryImportGuards.accept([read("Discrete Maths Seminar Group", 4, "12:00", "13:00", alternatives: alt)], ocrText: ocr)
        XCTAssertEqual(out.kept.first?.title, "Discrete Mathematics Seminar")
        XCTAssertEqual(out.kept.first?.check, false)
        // Neither grounded: the first reader's version, hedged single.
        let none = [ImportReadAlternative(title: "Philosophy of Mind", location: nil)]
        let hedged = MemoryImportGuards.accept([read("Neural Basket Theory", 4, "12:00", "13:00", alternatives: none)], ocrText: ocr)
        XCTAssertEqual(hedged.kept.first?.title, "Neural Basket Theory")
        XCTAssertEqual(hedged.kept.first?.checkReason, .single)
        // Room disagreement: the printed room wins.
        let rooms = [ImportReadAlternative(title: nil, location: "Mercer Hall 2.40")]
        let room = MemoryImportGuards.accept([read("Discrete Mathematics Seminar", 4, "12:00", "13:00", room: "Mercer Hall 2.48",
                                                   alternatives: rooms)], ocrText: ocr)
        XCTAssertEqual(room.kept.first?.location, "Mercer Hall 2.40")
    }

    func testT4TimeNotPrintedIsCheckedEvenWhenBothAgree() {
        let out = MemoryImportGuards.accept([read("Computer Systems", 2, "10:00", "12:00", printed: false)], ocrText: ocr)
        XCTAssertEqual(out.kept.count, 1)
        XCTAssertTrue(out.kept[0].check)
        XCTAssertEqual(out.kept[0].checkReason, .notPrinted)
    }

    func testMalformedWeeksKeptWithCheckWeeks() {
        let out = MemoryImportGuards.accept([read("Computer Systems", 2, "10:00", "12:00", weeks: "Wk A?")], ocrText: ocr)
        XCTAssertEqual(out.kept.first?.checkReason, .weeks)
        XCTAssertNil(out.kept.first?.weeks)
        XCTAssertEqual(out.kept.first?.weeksText, "Wk A?")
    }

    func testTimeTokens() {
        let tokens = MemoryImportGuards.timeTokens(in: "9:00 09:05 9am 1.30pm 12pm 14:00 l0:3O")
        for t in ["09:00", "21:00", "09:05", "13:30", "12:00", "14:00", "10:30"] { XCTAssertTrue(tokens.contains(t), t) }
        XCTAssertFalse(tokens.contains("01:30"))
    }

    func testFactsMustBeGroundedWithExactNumbers() {
        let facts = [
            ImportReadFact(text: "School of Computer Science at Northbridge University", kind: "fact", person: nil, when: nil, evidence: nil, replacesText: nil),
            ImportReadFact(text: "School of Computer Science at Southbridge University", kind: "fact", person: nil, when: nil, evidence: nil, replacesText: nil),
            ImportReadFact(text: "Week 1 begins 29 September", kind: "fact", person: nil, when: nil, evidence: nil, replacesText: nil),
        ]
        let kept = MemoryImportGuards.acceptFacts(facts, sources: [ocr])
        XCTAssertEqual(kept.map(\.text), ["School of Computer Science at Northbridge University"])
        XCTAssertTrue(MemoryImportGuards.acceptFacts(facts, sources: [""]).isEmpty)
    }

    func testUnreadable() {
        XCTAssertTrue(MemoryImportGuards.isUnreadable(quality: "unreadable", ocrText: ocr, facts: 2, entries: 3))
        XCTAssertTrue(MemoryImportGuards.isUnreadable(quality: "ok", ocrText: "", facts: 0, entries: 0))
        XCTAssertFalse(MemoryImportGuards.isUnreadable(quality: "ok", ocrText: "", facts: 1, entries: 0))
    }

    // MARK: Read -> set

    private func schedule(entries: [ImportReadEntry], validTo: String? = "2026-12-11", week1: String? = "2026-09-28",
                          weekly: Bool = true, cycle: ScheduleCycle? = nil) -> ImportReadSchedule {
        ImportReadSchedule(label: "Autumn term 2026 timetable", kind: .classes, timezone: "Europe/London", validFrom: "2026-09-28",
                           validTo: validTo, week1Monday: week1, week1Source: week1 == nil ? nil : "printed", cycle: cycle,
                           exceptDates: [], replacesRef: nil, weeklyPattern: weekly, truncated: false, hasParallel: false,
                           entries: entries)
    }

    private let importedAt = Date(timeIntervalSince1970: 1_790_078_400)   // Tue 22 Sep 2026 12:00 UTC

    func testOpenEndedSetIsCappedAtSixteenWeeks() {
        let read = schedule(entries: [], validTo: nil)
        let kept = MemoryImportGuards.accept([self.read("Computer Systems", 2, "10:00", "12:00")], ocrText: ocr).kept
        let built = ImportScheduleBuilder.set(from: read, kept: kept, setId: UUID(), documentId: UUID(), origin: ImportOrigin.share,
                                              requestTimezone: "Europe/London", importedAt: importedAt)
        XCTAssertEqual(built.set.validToSource, .cap)
        XCTAssertEqual(built.set.validTo, "2027-01-12")
        XCTAssertEqual(built.set.weekdayCoverage, [2])
        XCTAssertTrue(built.set.anchored)
    }

    func testUnanchoredWeeksAndCyclesAreHedged() {
        var cycleEntry = read("Lab", 1, "09:00", "11:00", weeks: nil)
        cycleEntry.cycleSlot = 1
        let entries = [read("Computer Systems", 2, "10:00", "12:00"), cycleEntry]
        let kept = MemoryImportGuards.accept(entries, ocrText: ocr + "\nLab").kept
        let built = ImportScheduleBuilder.set(from: schedule(entries: [], week1: nil, cycle: ScheduleCycle(length: 2, labels: ["A", "B"])),
                                              kept: kept, setId: UUID(), documentId: UUID(), origin: ImportOrigin.share,
                                              requestTimezone: "Europe/London", importedAt: importedAt)
        XCTAssertFalse(built.set.anchored)
        XCTAssertEqual(built.entries.first { $0.title == "Computer Systems" }?.checkReason, .weeks)
        XCTAssertEqual(built.entries.first { $0.title == "Lab" }?.checkReason, .cycle)
        XCTAssertTrue(built.entries.allSatisfy(\.check))
    }

    @MainActor
    func testSingleDaySourceStaysDated() {
        let kept = MemoryImportGuards.accept([read("Computer Systems", 4, "10:00", "12:00", weeks: nil)], ocrText: ocr).kept
        let setId = UUID()
        let built = ImportScheduleBuilder.set(from: schedule(entries: [], weekly: false), kept: kept, setId: setId, documentId: UUID(),
                                              origin: ImportOrigin.share, requestTimezone: "Europe/London", importedAt: importedAt)
        let write = ImportScheduleFallback.apply(ScheduleSnapshot(), ImportScheduleIncoming(
            set: built.set, entries: built.entries, jobSetId: setId, replacesSetId: nil, weeklyPattern: false, importedAt: importedAt))
        let entries = write.entries[setId] ?? []
        XCTAssertNil(entries.first?.weekday)
        XCTAssertEqual(entries.first?.dates, ["2026-09-24"])
        XCTAssertEqual(write.sets.first?.weekdayCoverage, [4])
    }

    @MainActor
    func testFallbackMergeUnionsOneJobAndReplacesOnExplicitSuperset() {
        let setId = UUID()
        let mon = MemoryImportGuards.accept([read("Algorithms and Data Structures", 1, "09:00", "11:00")], ocrText: ocr).kept
        let tue = MemoryImportGuards.accept([read("Computer Systems", 2, "10:00", "12:00")], ocrText: ocr).kept
        let a = ImportScheduleBuilder.set(from: schedule(entries: []), kept: mon, setId: setId, documentId: UUID(),
                                          origin: ImportOrigin.share, requestTimezone: "Europe/London", importedAt: importedAt)
        var snapshot = ScheduleSnapshot()
        let first = ImportScheduleFallback.apply(snapshot, ImportScheduleIncoming(set: a.set, entries: a.entries, jobSetId: setId,
                                                                                  replacesSetId: nil, weeklyPattern: true, importedAt: importedAt))
        snapshot.sets = first.sets
        snapshot.entries = first.entries
        let b = ImportScheduleBuilder.set(from: schedule(entries: []), kept: tue + mon, setId: setId, documentId: UUID(),
                                          origin: ImportOrigin.share, requestTimezone: "Europe/London", importedAt: importedAt)
        let second = ImportScheduleFallback.apply(snapshot, ImportScheduleIncoming(set: b.set, entries: b.entries, jobSetId: setId,
                                                                                   replacesSetId: nil, weeklyPattern: true, importedAt: importedAt))
        XCTAssertEqual(second.sets.map(\.id), [setId])
        XCTAssertEqual(second.entries[setId]?.map(\.title).sorted(), ["Algorithms and Data Structures", "Computer Systems"])
        XCTAssertEqual(second.sets.first?.weekdayCoverage, [1, 2])
        XCTAssertEqual(second.sets.first?.documentIds.count, 2)
        // A new job naming the old set as replaced, covering a superset of its weekdays.
        snapshot.sets = second.sets
        snapshot.entries = second.entries
        let newId = UUID()
        let c = ImportScheduleBuilder.set(from: schedule(entries: []), kept: tue + mon, setId: newId, documentId: UUID(),
                                          origin: ImportOrigin.share, requestTimezone: "Europe/London", importedAt: importedAt)
        let third = ImportScheduleFallback.apply(snapshot, ImportScheduleIncoming(set: c.set, entries: c.entries, jobSetId: newId,
                                                                                  replacesSetId: setId, weeklyPattern: true, importedAt: importedAt))
        XCTAssertEqual(third.sets.first { $0.id == setId }?.status, .replaced)
        XCTAssertEqual(third.sets.first { $0.id == setId }?.replacedBy, newId)
        XCTAssertNil(third.entries[setId])
    }

    // MARK: Response parsing

    func testResponseParserIsBounded() throws {
        let entries: [JSONValue] = (0..<200).map { i in
            ["weekday": 1, "start": "09:00", "end": "10:00", "title": .string("Class \(i)"), "time_printed": true, "agreement": "both",
             "weeks": "1-5, 7-11"]
        }
        let json: JSONValue = [
            "document": ["title": "Autumn timetable", "kind_guess": "timetable", "summary": "x", "quality": "ok"],
            "facts": .array((0..<20).map { .object(["text": .string("Fact \($0)"), "kind": "fact"]) }),
            "schedule": ["label": "Autumn", "kind": "classes", "timezone": "Europe/London", "valid_from": "2026-09-28",
                         "valid_to": "2026-13-40", "week1_monday": "2026-09-28", "except_dates": ["2026-11-02", "bad"],
                         "cycle": ["length": 2, "labels": ["A", "B"]], "weekly_pattern": true, "truncated": true,
                         "entries": .array(entries + [["weekday": 9, "start": "09:00", "end": "10:00", "title": "Bad"]])],
            "readers": ["agreement": 0.95, "dropped_by_validation": 2],
        ]
        let parsed = try XCTUnwrap(ImportResponseParser.parse(json))
        XCTAssertEqual(parsed.facts.count, 12)
        XCTAssertEqual(parsed.schedule?.entries.count, 150)
        XCTAssertNil(parsed.schedule?.validTo)
        XCTAssertEqual(parsed.schedule?.exceptDates, ["2026-11-02"])
        XCTAssertEqual(parsed.schedule?.cycle?.labels, ["A", "B"])
        XCTAssertEqual(parsed.schedule?.truncated, true)
        XCTAssertEqual(parsed.agreement, 0.95)
        XCTAssertEqual(parsed.dropped, 2)
        XCTAssertNil(ImportResponseParser.parse(["facts": []]))
    }

    func testWeeksParsing() {
        XCTAssertEqual(ImportWeeks.parse("1-5, 7-11"), [1...5, 7...11])
        XCTAssertEqual(ImportWeeks.parse("2\u{2013}11"), [2...11])
        XCTAssertEqual(ImportWeeks.parse("9"), [9...9])
        XCTAssertNil(ImportWeeks.parse("odd"))
        XCTAssertNil(ImportWeeks.parse("5-1"))
        XCTAssertNil(ImportWeeks.parse(""))
    }
}
