// s1023 journal J2/J7: masking, "remember privately" and memo lines in the journal
// (Conversation/Logic/ConversationJournalFormat.swift; critique C6, C7). Every value here is made up.

import XCTest

final class ConversationJournalMaskingTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_793_000_000)

    func testCredentialSpokenAloudIsSealed() {
        let masked = JournalMasking.mask("the wifi password is purple-otter-77, thanks", sealedValues: [])
        XCTAssertFalse(masked.contains("purple-otter-77"), masked)
        XCTAssertTrue(masked.contains(MemoryMasking.sealedToken))
        XCTAssertEqual(JournalMasking.mask("locker 108 near the window", sealedValues: []), "locker 108 near the window",
                       "room and locker numbers are not sealed")
        XCTAssertFalse(JournalMasking.mask("my account number is 12345678", sealedValues: []).contains("12345678"))
    }

    func testVaultSealedValuesAreSealedInEveryField() throws {
        let sealed = ["Q7-Kestrel"]
        let you = JournalRecord.you(text: "is it still Q7-Kestrel?", item: nil, addressed: true, late: false, sideTalk: false,
                                    kind: .clear, sealed: sealed)
        XCTAssertFalse(you.encodedString.contains("Kestrel"))
        let tool = JournalRecord.tool(name: "quick_search", call: "c", response: nil, arguments: #"{"query":"q7-kestrel"}"#,
                                      output: [:], ms: 1, muted: false, isPrivate: false, sealed: sealed)
        XCTAssertFalse(tool.encodedString.lowercased().contains("kestrel"))
        let r = QuickSearchResult(answer: "Q7-Kestrel is a model", facts: [], unsure: true, sources: [], live: false,
                                  searched: true, model: "m", serviceTier: nil, elapsedMs: 1)
        XCTAssertFalse(JournalRecord.result(call: "c", query: "x", result: r, sealed: sealed).encodedString.contains("Kestrel"))
        XCTAssertFalse(JournalRecord.card(kind: "fact", summary: "Code: Q7-Kestrel", sent: true, sealed: sealed)
            .encodedString.contains("Kestrel"))
    }

    func testRememberPrivatelyLineBecomesPrivateMarker() {
        var tracker = JournalPrivacyTracker()
        XCTAssertTrue(tracker.wearerLine("remember privately that my bank is the one on King Street", at: at))
        XCTAssertFalse(tracker.wearerLine("what's the weather", at: at.addingTimeInterval(200)))
        let f = JournalRecord.you(text: "remember privately that my bank is the one on King Street", item: nil, addressed: true,
                                  late: false, sideTalk: false, kind: .privateLine, sealed: [])
        XCTAssertEqual(f["text"], .string(JournalSchema.privateToken))
        XCTAssertEqual(f["private"], .bool(true))
        XCTAssertEqual(f["len"], .int("remember privately that my bank is the one on King Street".count))
    }

    /// Critique C6 (a): every line in the 60 s window after a bare request is private, side talk included.
    func testSideTalkBetweenPrivateRequestAndFactKeepsTheFactPrivate() {
        var tracker = JournalPrivacyTracker()
        XCTAssertTrue(tracker.wearerLine("remember something privately", at: at))
        XCTAssertTrue(tracker.wearerLine("sorry, one second", at: at.addingTimeInterval(4)), "a bystander's line in the window")
        XCTAssertTrue(tracker.wearerLine("my spare key is under the green pot", at: at.addingTimeInterval(9)),
                      "the fact itself, after the side talk, stays private")
        XCTAssertFalse(tracker.wearerLine("thanks", at: at.addingTimeInterval(75)), "the window is 60 s")
    }

    func testCarryWindowMarksOnlyLinesWithinSixtySeconds() {
        var tracker = JournalPrivacyTracker()
        XCTAssertTrue(tracker.wearerLine("remember the next thing privately", at: at))
        XCTAssertTrue(tracker.wearerLine("the alarm is set off by the back door", at: at.addingTimeInterval(59)))
        XCTAssertFalse(tracker.wearerLine("the alarm is set off by the back door", at: at.addingTimeInterval(61)))
    }

    /// Critique C6 (b): the memory tools' arguments of a private turn are private.
    func testRememberArgsOfAPrivateTurnArePrivate() {
        var tracker = JournalPrivacyTracker()
        _ = tracker.wearerLine("remember privately that my spare key is under the green pot", at: at)
        XCTAssertTrue(tracker.toolIsPrivate(name: "remember", arguments: #"{"fact":"Spare key is under the green pot"}"#,
                                            at: at.addingTimeInterval(2)))
        XCTAssertFalse(tracker.toolIsPrivate(name: "quick_search", arguments: #"{"query":"green pots"}"#, at: at))
        let fresh = JournalPrivacyTracker()
        XCTAssertTrue(fresh.toolIsPrivate(name: "save_note", arguments: #"{"fact":"keep this private: gate code"}"#, at: at),
                      "the fact itself asks for privacy")
        XCTAssertFalse(fresh.toolIsPrivate(name: "remember", arguments: #"{"fact":"Gym on Tuesdays"}"#, at: at))
        let f = JournalRecord.tool(name: "remember", call: "c", response: nil,
                                   arguments: #"{"fact":"Spare key is under the green pot","kind":"fact"}"#,
                                   output: ["saved": true], ms: 3, muted: false, isPrivate: true, sealed: [])
        XCTAssertEqual(f["args"]?["fact"], .string(JournalSchema.privateToken))
        XCTAssertEqual(f["private"], .bool(true))
        XCTAssertFalse(f.encodedString.contains("green pot"))
    }

    func testAsterLineWithARevealedValueIsSealed() {
        let f = JournalRecord.aster(text: "Your door code is 4471.", response: "r", textOnly: false, sealed: [])
        XCTAssertFalse(f["text"]?.stringValue?.contains("4471") ?? true)
    }

    func testMemoLinesAreNeverKeptInClear() {
        let f = JournalRecord.you(text: "notes for the meeting with the landlord", item: "i", addressed: false, late: false,
                                  sideTalk: false, kind: .memo, sealed: [])
        XCTAssertEqual(f["text"], .string(JournalSchema.memoToken))
        XCTAssertEqual(f["memo"], .bool(true))
        XCTAssertEqual(f["len"], .int(39))
    }
}

private extension Dictionary where Key == String, Value == JSONValue {
    var encodedString: String { JSONValue.object(self).encodedString() }
}
