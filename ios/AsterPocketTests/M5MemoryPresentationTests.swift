// Patch M5 Memory page wording and pure page logic (docs/memory-import-m5/SPEC.md rev 2 §3.2, §6, §8;
// BUILD_PLAN P2 tests, owner U). Pure: MemoryImportCopy, MemoryPresentation, MemoryTimetablePresentation,
// MemoryScheduleEdits, MemoryScheduleDates, MemoryICS, MemoryImportExport, MemoryAddJobs.
// UI screens are checked by the integrator's simulator screenshots in Step 6. Nothing here is hardware-verified.

import XCTest

final class M5MemoryPresentationTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-10-02T12:00:00Z")!

    private func doc(_ status: DocStatus, kind: DocKind = .image, created: TimeInterval = -60, statusLine: String? = nil,
                     setId: UUID? = nil, facts: Int = 0, origin: String = ImportOrigin.share, title: String = "Timetable") -> MemoryDocument {
        let at = now.addingTimeInterval(created)
        return MemoryDocument(id: UUID(), importOrigin: origin, kind: kind, title: title, kindGuess: nil, summary: nil,
                              createdAt: at, updatedAt: at, mime: nil, pageCount: nil, sha256: "ab", thumbId: nil,
                              textPartIds: [], scheduleSetId: setId, factIds: (0..<facts).map { _ in UUID() }, status: status,
                              statusLine: statusLine, attempts: 0, lastAttemptAt: nil, originalStored: false, url: nil)
    }

    private func entry(_ weekday: Int?, _ start: String, _ end: String, _ title: String, group: String? = nil, check: Bool = false,
                       reason: CheckReason? = nil, weeks: [ClosedRange<Int>]? = nil) -> ScheduleEntry {
        ScheduleEntry(id: UUID(), weekday: weekday, start: start, end: end, title: title, shortTitle: nil, kind: nil, location: "B12",
                      notes: nil, group: group, weeks: weeks, weeksText: nil, cycleSlot: nil, dateRanges: nil, dates: nil,
                      timePrinted: true, check: check, checkReason: reason, latestNoteId: nil, edited: false, agreement: .both)
    }

    private func set(label: String = "Autumn term 2026 timetable", kind: ScheduleKind = .classes, validTo: String? = "2026-12-11",
                     source: ValidToSource = .printed, anchored: Bool = true, cycle: ScheduleCycle? = nil, parallel: Bool = false,
                     hidden: [String] = [], status: ScheduleSetStatus = .active, replacedAt: Date? = nil) -> ScheduleSet {
        ScheduleSet(id: UUID(), label: label, kind: kind, timezone: "Europe/London", validFrom: "2026-09-28", validTo: validTo,
                    validToSource: source, week1Monday: anchored ? "2026-09-28" : nil, anchored: anchored, cycle: cycle,
                    exceptDates: [], hasParallel: parallel, hiddenGroups: hidden, documentIds: [], importOrigin: ImportOrigin.share,
                    status: status, replacedBy: nil, replacedAt: replacedAt, weekdayCoverage: [1, 2, 3, 4, 5], truncated: false,
                    createdAt: now, updatedAt: now)
    }

    // MARK: SPEC §8: every state maps to its exact line

    func testAcceptResultsMapToExactLines() {
        XCTAssertEqual(MemoryImportCopy.acceptLine(.accepted(documentIds: [UUID()])), "Saved")
        XCTAssertEqual(MemoryImportCopy.acceptLine(.alreadySaved(documentId: UUID())), "Already saved")
        XCTAssertEqual(MemoryImportCopy.acceptLine(.rereading(documentId: UUID())), "Reading\u{2026}")
        XCTAssertEqual(MemoryImportCopy.acceptLine(.refused(.memoryOff)), "Couldn\u{2019}t save \u{00B7} Memory is off")
        XCTAssertEqual(MemoryImportCopy.acceptLine(.refused(.documentsFull)), "Memory full \u{00B7} Tidy up documents")
        XCTAssertEqual(MemoryImportCopy.acceptLine(.refused(.tooMany)), "Too many items \u{00B7} Up to 10 photos")
        XCTAssertEqual(MemoryImportCopy.acceptLine(.refused(.tooLarge)), "PDF too large \u{00B7} Up to 25 MB")
    }

    func testOnlyAcceptedSaysSaved() {
        let others: [ImportAccept] = [.alreadySaved(documentId: UUID()), .rereading(documentId: UUID())]
            + ImportRefusal.allCases.map { .refused($0) }
        for r in others {
            let line = MemoryImportCopy.acceptLine(r) ?? ""
            XCTAssertNotEqual(line, "Saved", "\(r)")
            XCTAssertFalse(line.hasPrefix("Saved"), "\(r)")
        }
    }

    func testDocumentStatusLinesPerSpec() {
        let n = now
        XCTAssertEqual(MemoryImportCopy.documentStatus(doc(.reading), entryCount: nil, setKind: nil, now: n), "Reading\u{2026}")
        XCTAssertEqual(MemoryImportCopy.documentStatus(doc(.reading, statusLine: MemoryImportCopy.waitingForServer), entryCount: nil,
                                                       setKind: nil, now: n), "Waiting for Aster\u{2019}s server update")
        XCTAssertEqual(MemoryImportCopy.documentStatus(doc(.failed), entryCount: nil, setKind: nil, now: n), "Not read \u{00B7} Try again")
        XCTAssertEqual(MemoryImportCopy.documentStatus(doc(.unreadable), entryCount: nil, setKind: nil, now: n), "Couldn\u{2019}t read \u{00B7} Re-read")
        XCTAssertEqual(MemoryImportCopy.documentStatus(doc(.locked, kind: .pdf), entryCount: nil, setKind: nil, now: n), "Locked PDF \u{00B7} Unlock")
        XCTAssertEqual(MemoryImportCopy.documentStatus(doc(.needsSignIn, kind: .url), entryCount: nil, setKind: nil, now: n),
                       "Page needs sign-in \u{00B7} Share a screenshot")
        XCTAssertEqual(MemoryImportCopy.documentStatus(doc(.partial), entryCount: 7, setKind: .classes, now: n),
                       "Some classes couldn\u{2019}t be read \u{00B7} Re-read")
        XCTAssertEqual(MemoryImportCopy.documentStatus(doc(.done, setId: UUID()), entryCount: 10, setKind: .classes, now: n),
                       "Timetable \u{00B7} 10 classes")
        XCTAssertEqual(MemoryImportCopy.documentStatus(doc(.done, facts: 3), entryCount: nil, setKind: nil, now: n), "3 facts")
        XCTAssertEqual(MemoryImportCopy.documentStatus(doc(.done, facts: 1), entryCount: nil, setKind: nil, now: n), "1 fact")
        XCTAssertEqual(MemoryImportCopy.documentStatus(doc(.done, setId: UUID()), entryCount: 1, setKind: .classes, now: n),
                       "Timetable \u{00B7} 1 class")
    }

    func testFailedDocumentNeverReadsReading() {
        // Whatever the stored override says, a failed document reads "Not read · Try again".
        for line in [nil, MemoryImportCopy.reading, MemoryImportCopy.waitingForServer, "anything"] {
            let s = MemoryImportCopy.documentStatus(doc(.failed, statusLine: line), entryCount: nil, setKind: nil, now: now)
            XCTAssertEqual(s, MemoryImportCopy.notRead)
            XCTAssertFalse(s.contains("Reading"))
        }
        // A free-text override never replaces "Reading…" with something else either.
        XCTAssertEqual(MemoryImportCopy.documentStatus(doc(.reading, statusLine: "Saved"), entryCount: nil, setKind: nil, now: now),
                       MemoryImportCopy.reading)
    }

    func testReadingNeverStaysReadingAfter14Days() {
        let old = doc(.reading, created: -(14 * 86_400 + 1))
        XCTAssertEqual(MemoryImportCopy.documentStatus(old, entryCount: nil, setKind: nil, now: now), "Not read \u{00B7} Try again")
        XCTAssertEqual(MemoryImportCopy.documentAction(old, now: now), .reread)
        let young = doc(.reading, created: -(13 * 86_400))
        XCTAssertEqual(MemoryImportCopy.documentStatus(young, entryCount: nil, setKind: nil, now: now), "Reading\u{2026}")
        XCTAssertEqual(MemoryImportCopy.documentAction(young, now: now), .none)
    }

    func testDocumentActions() {
        XCTAssertEqual(MemoryImportCopy.documentAction(doc(.failed), now: now), .reread)
        XCTAssertEqual(MemoryImportCopy.documentAction(doc(.unreadable), now: now), .reread)
        XCTAssertEqual(MemoryImportCopy.documentAction(doc(.partial), now: now), .reread)
        XCTAssertEqual(MemoryImportCopy.documentAction(doc(.locked, kind: .pdf), now: now), .unlock)
        XCTAssertEqual(MemoryImportCopy.documentAction(doc(.done), now: now), .none)
        XCTAssertEqual(MemoryImportCopy.documentAction(doc(.needsSignIn), now: now), .none)
    }

    func testUnknownStatusFromNewerBuildIsNotAReadOrSave() {
        let s = MemoryImportCopy.documentStatus(doc(.unknown), entryCount: nil, setKind: nil, now: now)
        XCTAssertNotEqual(s, MemoryImportCopy.reading)
        XCTAssertNotEqual(s, MemoryImportCopy.saved)
    }

    func testOtherSpecLinesPinned() {
        XCTAssertEqual(MemoryImportCopy.sentToAster, "Sent to Aster")
        XCTAssertEqual(MemoryImportCopy.couldntSend, "Couldn\u{2019}t send \u{00B7} Try again")
        XCTAssertEqual(MemoryImportCopy.openAsterOnce, "Open Aster once, then share again")
        XCTAssertEqual(MemoryImportCopy.unreadableLens, "Couldn\u{2019}t read that photo \u{00B7} Try closer")
        XCTAssertEqual(MemoryImportCopy.termEndNotSet, "Term end not set")
        XCTAssertEqual(MemoryImportCopy.noEndDate, "No end date on this timetable")
        XCTAssertEqual(MemoryImportCopy.weeksNotApplied, "Week numbers not applied \u{00B7} Set week 1")
        XCTAssertEqual(MemoryImportCopy.whichWeek(firstLabel: "A"), "Which week is this? \u{00B7} This is Week A")
        XCTAssertEqual(MemoryImportCopy.captureFailed, "Couldn\u{2019}t take the photo")
        XCTAssertEqual(MemoryImportCopy.cameraBusy, "Camera\u{2019}s busy, try again")
        XCTAssertEqual(MemoryImportCopy.cameraOffHere, "Camera\u{2019}s off here, share it from your phone.")
        XCTAssertEqual(MemoryImportCopy.timeLabel("12:00", hedged: true), "12:00?")
        XCTAssertEqual(MemoryImportCopy.timeLabel("12:00", hedged: false), "12:00")
    }

    // MARK: Backup full (SPEC §2.5, T20 display side)

    func testBackupFullLineAppearsWhenAnyRowRefused() {
        XCTAssertNil(MemoryImportCopy.backupFullLine(refused: 0))
        XCTAssertEqual(MemoryImportCopy.backupFullLine(refused: 1), "Backup full \u{00B7} 1 item only on this phone")
        XCTAssertEqual(MemoryImportCopy.backupFullLine(refused: 1_204), "Backup full \u{00B7} 1,204 items only on this phone")
    }

    // MARK: Origin chips (SPEC §6 item 3)

    func testOriginChips() {
        let expected: [String: String] = [ImportOrigin.share: "Shared", ImportOrigin.photos: "Photos", ImportOrigin.files: "Files",
                                          ImportOrigin.paste: "Pasted", ImportOrigin.glasses: "Glasses camera",
                                          ImportOrigin.web: "Web page", ImportOrigin.ical: "Calendar file"]
        for o in ImportOrigin.all {
            XCTAssertEqual(MemoryImportCopy.originChip(source: .autoLearned, importOrigin: o), expected[o], o)
        }
        XCTAssertEqual(MemoryImportCopy.originChip(source: .autoLearned, importOrigin: nil), "Conversation (auto)")
        XCTAssertEqual(MemoryImportCopy.originChip(source: .voiceAsked, importOrigin: nil), "Voice")
        XCTAssertEqual(MemoryImportCopy.originChip(source: .saveThat, importOrigin: nil), "Voice")
        XCTAssertEqual(MemoryImportCopy.originChip(source: .phoneTyped, importOrigin: nil), "Typed")
        XCTAssertEqual(MemoryImportCopy.originChip(source: .autoLearned, importOrigin: "future-origin"), "Imported")
    }

    func testImportedFactRowCarriesOriginChipAndProvenance() {
        let at = now.addingTimeInterval(-60)
        var r = MemoryRecord(id: UUID(), kind: .fact, text: "Maths lecture Mondays 9:00 in B12", subject: nil, sealedSpans: [],
                             isPrivate: false, pinned: false, personId: nil, place: nil, createdAt: at, updatedAt: at,
                             dateUnknown: false, timeZone: "Europe/London", expiresAt: nil, source: .autoLearned,
                             consentSurface: .phone, version: 1)
        XCTAssertEqual(MemoryPresentation.row(r, personName: nil, revealed: false, now: now).origin, "Conversation (auto)")
        XCTAssertTrue(MemoryPresentation.provenance(r).hasPrefix(MemoryPresentation.learnedLabel))
        r.importOrigin = ImportOrigin.photos
        r.documentId = UUID()
        XCTAssertEqual(MemoryPresentation.row(r, personName: nil, revealed: false, now: now).origin, "Photos")
        XCTAssertTrue(MemoryPresentation.provenance(r).hasPrefix("Added from Photos \u{00B7} "))
    }

    // MARK: Waiting row and the key row (SPEC §3.1, §2.6)

    func testWaitingRow() {
        XCTAssertNil(MemoryImportCopy.waitingLine(count: 0, importAvailable: true))
        XCTAssertEqual(MemoryImportCopy.waitingLine(count: 1, importAvailable: true), "1 shared item waiting \u{00B7} Read now")
        XCTAssertEqual(MemoryImportCopy.waitingLine(count: 3, importAvailable: true), "3 shared items waiting \u{00B7} Read now")
        // BUILD_PLAN §5: with the flag off the row says memory is off and never offers a save.
        XCTAssertEqual(MemoryImportCopy.waitingLine(count: 1, importAvailable: false),
                       "1 shared item waiting \u{00B7} Couldn\u{2019}t save \u{00B7} Memory is off")
    }

    func testKeyAccessLine() {
        XCTAssertEqual(MemoryImportCopy.keyAccessLine(report: "TEAMID1234.app.aster.pocket"), "Key: app only")
        XCTAssertEqual(MemoryImportCopy.keyAccessLine(report: nil), "Key: not read")
        XCTAssertEqual(MemoryImportCopy.keyAccessLine(report: ""), "Key: not read")
        XCTAssertEqual(MemoryImportCopy.keyAccessLine(report: "group.app.aster.pocket.inbox"),
                       "Key: in group group.app.aster.pocket.inbox \u{00B7} not app only")
        XCTAssertNotEqual(MemoryImportCopy.keyAccessLine(report: "TEAMID1234.app.aster.pocket.share"), "Key: app only")
        XCTAssertNotEqual(MemoryImportCopy.keyAccessLine(report: "TEAMID1234.app.aster"), "Key: app only")
    }

    // MARK: Schedule sets (SPEC §6 item 2)

    func testSetTitleAndTermEnd() {
        let s = set()
        XCTAssertEqual(MemoryImportCopy.setTitle(s, entryCount: 10), "Autumn term 2026 timetable \u{00B7} 10 classes \u{00B7} until 11 Dec")
        let capped = set(validTo: "2027-01-21", source: .cap)
        XCTAssertEqual(MemoryImportCopy.setTitle(capped, entryCount: 1), "Autumn term 2026 timetable \u{00B7} 1 class \u{00B7} Term end not set")
        XCTAssertEqual(MemoryImportCopy.setTitle(set(label: " ", kind: .work, validTo: nil), entryCount: 4),
                       "Rota \u{00B7} 4 shifts \u{00B7} Term end not set")
    }

    func testSetNotices() {
        let unanchored = set(anchored: false)
        XCTAssertEqual(MemoryImportCopy.setNotices(unanchored, entries: [entry(1, "09:00", "10:00", "Maths", weeks: [1...5])]),
                       ["Week numbers not applied \u{00B7} Set week 1"])
        XCTAssertEqual(MemoryImportCopy.setNotices(unanchored, entries: [entry(1, "09:00", "10:00", "Maths")]), [])
        let ab = set(cycle: ScheduleCycle(length: 2, labels: ["A", "B"], anchorMonday: nil, anchorSlot: nil))
        XCTAssertEqual(MemoryImportCopy.setNotices(ab, entries: []), ["Which week is this? \u{00B7} This is Week A"])
        let anchoredAB = set(cycle: ScheduleCycle(length: 2, labels: ["A", "B"], anchorMonday: "2026-09-28", anchorSlot: 0))
        XCTAssertEqual(MemoryImportCopy.setNotices(anchoredAB, entries: []), [])
    }

    func testRestoreWindow() {
        let r = set(status: .replaced, replacedAt: now.addingTimeInterval(-29 * 86_400))
        XCTAssertTrue(MemoryImportCopy.canRestore(r, now: now))
        XCTAssertFalse(MemoryImportCopy.canRestore(set(status: .replaced, replacedAt: now.addingTimeInterval(-31 * 86_400)), now: now))
        XCTAssertFalse(MemoryImportCopy.canRestore(set(), now: now))
    }

    func testCheckReasonsHaveLines() {
        for r in CheckReason.allCases {
            XCTAssertFalse(MemoryImportCopy.checkReasonLine(r).isEmpty)
            XCTAssertFalse(MemoryImportCopy.checkReasonLine(r).hasSuffix("?"), "a hedge is never a question")
        }
    }

    // MARK: Week view (pattern fallback, grid geometry, chips)

    func testPatternSkipsHiddenGroupsAndDatedEntriesAndKeepsHedge() {
        let s = set(parallel: true, hidden: ["Lab Group B"])
        let entries = [entry(1, "09:00", "11:00", "Maths"),
                       entry(2, "14:00", "16:00", "Lab", group: "Lab Group A"),
                       entry(2, "14:00", "16:00", "Lab", group: "Lab Group B"),
                       entry(3, "12:00", "13:00", "Seminar", check: true, reason: .notPrinted),
                       entry(nil, "10:00", "11:00", "Open day")]
        let items = MemoryTimetablePresentation.patternItems(set: s, entries: entries)
        XCTAssertEqual(items.map(\.title), ["Maths", "Lab", "Seminar"])
        XCTAssertEqual(items.map(\.group), [nil, "Lab Group A", nil])
        XCTAssertEqual(items.last?.hedged, true)
        XCTAssertEqual(items.last?.checkReason, .notPrinted)
        XCTAssertEqual(MemoryTimetablePresentation.detailLine(items.last!), "12:00?\u{2013}13:00 \u{00B7} B12")
        XCTAssertEqual(MemoryTimetablePresentation.groups(set: s, entries: entries), ["Lab Group A", "Lab Group B"])
        XCTAssertEqual(MemoryTimetablePresentation.groups(set: set(), entries: entries), [])
    }

    func testVisibleWeekdaysAndWindow() {
        let s = set()
        let weekday = MemoryTimetablePresentation.patternItems(set: s, entries: [entry(1, "09:00", "10:00", "A")])
        XCTAssertEqual(MemoryTimetablePresentation.visibleWeekdays(weekday), [1, 2, 3, 4, 5])
        XCTAssertEqual(MemoryTimetablePresentation.window(weekday).start, 8 * 60)
        XCTAssertEqual(MemoryTimetablePresentation.window(weekday).end, 20 * 60)
        let late = MemoryTimetablePresentation.patternItems(set: s, entries: [entry(6, "07:30", "21:10", "Shift")])
        XCTAssertEqual(MemoryTimetablePresentation.visibleWeekdays(late), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(MemoryTimetablePresentation.window(late).start, 7 * 60)
        XCTAssertEqual(MemoryTimetablePresentation.window(late).end, 22 * 60)
        let f = MemoryTimetablePresentation.frame(weekday[0], window: (8 * 60, 20 * 60))!
        XCTAssertEqual(f.top, 1.0 / 12.0, accuracy: 1e-9)
        XCTAssertEqual(f.height, 1.0 / 12.0, accuracy: 1e-9)
        // Review fix: an end before the start is an overnight entry (iCal shifts): drawn to the end of the window.
        let overnight = MemoryWeekItem(entryId: UUID(), setId: s.id, weekday: 1, start: "10:00", end: "09:00", title: "x", hedged: false)
        XCTAssertEqual(MemoryTimetablePresentation.frame(overnight, window: (8 * 60, 20 * 60))?.height ?? 0, 10.0 / 12.0, accuracy: 1e-9)
        let bad = MemoryWeekItem(entryId: UUID(), setId: s.id, weekday: 1, start: "10:00", end: "9:x", title: "x", hedged: false)
        XCTAssertNil(MemoryTimetablePresentation.frame(bad, window: (8 * 60, 20 * 60)))
    }

    // MARK: Edits (pure; P5's store writes the result)

    func testLooksRightAndEdit() {
        let e = entry(1, "12:00", "13:00", "Seminar", check: true, reason: .single)
        let ok = MemoryScheduleEdits.looksRight(e)
        XCTAssertFalse(ok.check)
        XCTAssertNil(ok.checkReason)
        XCTAssertFalse(ok.edited)
        let ed = MemoryScheduleEdits.edited(e)
        XCTAssertTrue(ed.edited)
        XCTAssertFalse(ed.check)
    }

    func testGroupToggleAndCycleAnchorAndWeek1() {
        let s = set(parallel: true)
        let hidden = MemoryScheduleEdits.toggleGroup(s, group: "Lab Group B")
        XCTAssertEqual(hidden.hiddenGroups, ["Lab Group B"])
        XCTAssertEqual(MemoryScheduleEdits.toggleGroup(hidden, group: "Lab Group B").hiddenGroups, [])

        let ab = set(cycle: ScheduleCycle(length: 2, labels: ["A", "B"], anchorMonday: nil, anchorSlot: nil))
        let entries = [entry(1, "09:00", "10:00", "A-only", check: true, reason: .cycle),
                       entry(1, "11:00", "12:00", "Single", check: true, reason: .single)]
        let (anchored, changed) = MemoryScheduleEdits.anchorCycle(ab, entries: entries, monday: "2026-10-05", slot: 1)
        XCTAssertEqual(anchored.cycle?.anchorMonday, "2026-10-05")
        XCTAssertEqual(anchored.cycle?.anchorSlot, 1)
        XCTAssertEqual(changed.map(\.title), ["A-only"])
        XCTAssertFalse(changed[0].check)
        XCTAssertTrue(MemoryScheduleEdits.anchorCycle(set(), entries: entries, monday: "2026-10-05", slot: 0).1.isEmpty)

        let un = set(anchored: false)
        let w = [entry(1, "09:00", "10:00", "Wk", check: true, reason: .weeks, weeks: [1...5]),
                 entry(1, "11:00", "12:00", "Malformed", check: true, reason: .weeks)]
        let (fixed, cleared) = MemoryScheduleEdits.setWeek1(un, entries: w, monday: "2026-09-28")
        XCTAssertTrue(fixed.anchored)
        XCTAssertEqual(fixed.week1Monday, "2026-09-28")
        XCTAssertEqual(cleared.map(\.title), ["Wk"], "malformed weeks stay hedged")
    }

    func testValidityEditLeavesTheCap() {
        let capped = set(validTo: "2027-01-21", source: .cap)
        let edited = MemoryScheduleEdits.setValidity(capped, from: "2026-09-28", to: "2026-12-11")
        XCTAssertEqual(edited.validToSource, .edited)
        XCTAssertEqual(MemoryImportCopy.untilPart(edited), "until 11 Dec")
        XCTAssertEqual(MemoryScheduleEdits.setValidity(capped, from: nil, to: "2027-01-21").validToSource, .cap)
        let cleared = MemoryScheduleEdits.setValidity(set(), from: nil, to: nil)
        XCTAssertEqual(cleared.validToSource, .cap)
        XCTAssertEqual(MemoryImportCopy.untilPart(cleared), "Term end not set")
    }

    func testWeeksParsing() {
        XCTAssertEqual(MemoryScheduleEdits.parseWeeks(""), .everyWeek)
        XCTAssertEqual(MemoryScheduleEdits.parseWeeks("1-5, 7-11"), .ranges([1...5, 7...11]))
        XCTAssertEqual(MemoryScheduleEdits.parseWeeks("1\u{2013}5,7"), .ranges([1...5, 7...7]))
        XCTAssertEqual(MemoryScheduleEdits.parseWeeks("odd"), .invalid)
        XCTAssertEqual(MemoryScheduleEdits.parseWeeks("5-1"), .invalid)
        XCTAssertEqual(MemoryScheduleEdits.parseWeeks("0"), .invalid)
        XCTAssertEqual(MemoryScheduleEdits.weeksText([1...5, 7...7]), "1-5, 7")
    }

    func testEntryValidation() {
        XCTAssertNil(MemoryScheduleEdits.validate(entry(1, "09:00", "10:00", "Maths")))
        XCTAssertNotNil(MemoryScheduleEdits.validate(entry(1, "10:00", "09:00", "Maths")))
        XCTAssertNotNil(MemoryScheduleEdits.validate(entry(1, "09:00", "10:00", "  ")))
        XCTAssertNotNil(MemoryScheduleEdits.validate(entry(1, "9", "10:00", "Maths")))
        XCTAssertNotNil(MemoryScheduleEdits.validate(entry(1, "09:00", "10:00", String(repeating: "x", count: 81))))
    }

    // MARK: Dates

    func testDatesInSetZone() {
        // 23:30 UTC on Sunday 4 Oct is 00:30 on Monday 5 Oct in London (BST), so the week is the one of 5 Oct.
        let lateSunday = ISO8601DateFormatter().date(from: "2026-10-04T23:30:00Z")!
        let m = MemoryScheduleDates.monday(of: lateSunday, timeZone: "Europe/London")
        XCTAssertEqual(MemoryScheduleDates.iso(m, timeZone: "Europe/London"), "2026-10-05")
        let midSunday = ISO8601DateFormatter().date(from: "2026-10-04T12:00:00Z")!
        XCTAssertEqual(MemoryScheduleDates.iso(MemoryScheduleDates.monday(of: midSunday, timeZone: "Europe/London"), timeZone: "Europe/London"),
                       "2026-09-28")
        XCTAssertNil(MemoryScheduleDates.date(iso: "2026-02-30", timeZone: "Europe/London"))
        XCTAssertEqual(MemoryScheduleDates.shortDay(iso: "2026-12-11"), "11 Dec")
        XCTAssertEqual(MemoryScheduleDates.minutes("09:05"), 545)
        XCTAssertNil(MemoryScheduleDates.minutes("24:00"))
        XCTAssertEqual(MemoryScheduleDates.hhmm(minutes: 545), "09:05")
    }

    // MARK: Export additions (SPEC §6 item 7)

    func testICSBuildIsUTCEscapedFoldedAndHedged() {
        let start = ISO8601DateFormatter().date(from: "2026-10-05T08:00:00Z")!
        let ics = MemoryICS.build(events: [
            MemoryICSEvent(uid: "e1", start: start, end: start.addingTimeInterval(3600), title: "Maths, Lecture; 1", location: "B12"),
            MemoryICSEvent(uid: "e2", start: start.addingTimeInterval(7200), end: start.addingTimeInterval(10800),
                           title: String(repeating: "Long title ", count: 10), location: nil, hedged: true),
        ], stamp: now)
        XCTAssertTrue(ics.hasPrefix("BEGIN:VCALENDAR\r\n"))
        XCTAssertTrue(ics.hasSuffix("END:VCALENDAR\r\n"))
        XCTAssertTrue(ics.contains("DTSTART:20261005T080000Z\r\n"))
        XCTAssertTrue(ics.contains("SUMMARY:Maths\\, Lecture\\; 1\r\n"))
        XCTAssertTrue(ics.contains("(time not certain)"))
        for line in ics.components(separatedBy: "\r\n") { XCTAssertLessThanOrEqual(line.utf8.count, 75) }
        XCTAssertEqual(ics.components(separatedBy: "BEGIN:VEVENT").count - 1, 2)
    }

    func testImportExportJSONHasDocumentsAndSchedules() throws {
        let s = set()
        let d = doc(.done, setId: s.id)
        let snap = ScheduleSnapshot(sets: [s], entries: [s.id: [entry(1, "09:00", "10:00", "Maths")]])
        let data = try MemoryImportExport.json(documents: [d], texts: [d.id: "MON 09:00 Maths"], snapshot: snap)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let docs = try XCTUnwrap(obj["documents"] as? [[String: Any]])
        XCTAssertEqual(docs.first?["text"] as? String, "MON 09:00 Maths")
        XCTAssertEqual(docs.first?["origin"] as? String, ImportOrigin.share)
        let scheds = try XCTUnwrap(obj["schedules"] as? [[String: Any]])
        XCTAssertEqual((scheds.first?["entries"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(MemoryImportCopy.exportNames(date: now, calendar: Calendar(identifier: .gregorian)).ics, "aster-timetable-2026-10-02.ics")
    }

    // MARK: Add menu jobs (SPEC §3.2)

    func testPastedTextAndLinks() {
        XCTAssertNil(MemoryAddJobs.pastedTextItem("   "))
        let text = MemoryAddJobs.pastedTextItem("Gym on Tuesdays at 7")
        XCTAssertEqual(text?.kind, .text)
        XCTAssertEqual(text?.text, "Gym on Tuesdays at 7")
        let feed = MemoryAddJobs.pastedTextItem("webcal://uni.example/timetable/abc")
        XCTAssertEqual(feed?.kind, .ical)
        XCTAssertEqual(feed?.url, "webcal://uni.example/timetable/abc")
        XCTAssertEqual(MemoryAddJobs.pastedTextItem("https://uni.example/my.ics?token=1")?.kind, .ical)
        XCTAssertEqual(MemoryAddJobs.pastedTextItem("https://uni.example/timetable")?.kind, .url)
        XCTAssertEqual(MemoryAddJobs.pastedTextItem("see https://uni.example/timetable")?.kind, .text)
        XCTAssertEqual(MemoryImportCopy.subscribeURL("https://uni.example/my.ics"), "webcal://uni.example/my.ics")
        XCTAssertFalse(MemoryImportCopy.isFeedLink("http://uni.example/my.ics"), "feeds are fetched over https only")
    }

    func testCountsAndOrigins() {
        let img = ImportJobItem(kind: .image, uti: "public.jpeg", data: Data([1]))
        let pdf = ImportJobItem(kind: .pdf, uti: "com.adobe.pdf", data: Data([1]))
        let ics = ImportJobItem(kind: .ical, uti: "com.apple.ical.ics", data: Data([1]))
        XCTAssertNil(MemoryAddJobs.countRefusal(Array(repeating: img, count: 10)))
        XCTAssertEqual(MemoryAddJobs.countRefusal(Array(repeating: img, count: 11)), .tooMany)
        XCTAssertNil(MemoryAddJobs.countRefusal(Array(repeating: pdf, count: 3)))
        XCTAssertEqual(MemoryAddJobs.countRefusal(Array(repeating: pdf, count: 4)), .tooMany)
        XCTAssertEqual(MemoryAddJobs.fileOrigin([ics]), ImportOrigin.ical)
        XCTAssertEqual(MemoryAddJobs.fileOrigin([ics, pdf]), ImportOrigin.files)
        let job = MemoryAddJobs.job(origin: ImportOrigin.photos, items: [img], now: now, timeZone: "Europe/London")
        XCTAssertEqual(job.origin, "photos")
        XCTAssertEqual(job.timezone, "Europe/London")
        XCTAssertNil(job.inboxJobId)
    }

    func testDocumentsNewestFirstAndTitleFallback() {
        let old = doc(.done, created: -3600), new = doc(.done, created: -60)
        XCTAssertEqual(MemoryImportCopy.sortedDocuments([old, new]).map(\.id), [new.id, old.id])
        XCTAssertEqual(MemoryImportCopy.documentTitle(doc(.reading, kind: .pdf, title: "  ")), "PDF")
        XCTAssertEqual(LensDaySummaryCopy.title, "Day summary on the first dashboard")
    }
}
