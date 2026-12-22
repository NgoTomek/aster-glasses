// Wave 2 leave-now L9 follow-up (schedule.json shared infra #5 and its +Events / +ToolDelegate rows): the ordered
// phone-intent chain, hostless.
// - The one pinned order (it replaces the per-feature order pins) and each entry's trigger points.
// - One claim per turn: a trigger point's run stops at the entry that claimed the turn.
// - The claim query: a voice command first, then the entries in the chain's order.
// - The responseDone fallback skips: one OR in the chain's order.
// - Source pins on the app files this target cannot run: each +Events trigger point makes exactly one chain call and no entry
//   is called anywhere but the chain; the fallback skips go through the one helper; the keep rules follow the order.
// Synthetic words only. Nothing here is hardware-verified.

import XCTest

final class PhoneIntentChainTests: XCTestCase {
    // MARK: - The chain (pure)

    func testTheChainOrderIsPinned() {
        XCTAssertEqual(PhoneIntentChain.order, [.meetingBrief, .dayBrief, .calendar, .capture, .leave, .phoneIntentCard])
        // The calendar's pattern decides at all three trigger points, and so will the three features that follow it; the
        // leave card and the weather and time card need the reply's audio, so a tool call is not their trigger.
        XCTAssertEqual(PhoneIntentChain.entries(at: .toolCall), [.meetingBrief, .dayBrief, .calendar, .capture])
        XCTAssertEqual(PhoneIntentChain.entries(at: .reply), PhoneIntentChain.order)
        XCTAssertEqual(PhoneIntentChain.entries(at: .transcript), PhoneIntentChain.order)
        // The trigger codes the entries log (calendar_intent.trigger, leave_voice.trigger).
        XCTAssertEqual(PhoneIntentTrigger.allCases.map(\.rawValue), ["tool_call", "reply", "transcript"])
        // card_fallback.reason: the calendar keeps its frame's code.
        XCTAssertEqual(PhoneIntentEntry.calendar.fallbackReason, "agenda")
        XCTAssertEqual(PhoneIntentEntry.leave.fallbackReason, "leave")
    }

    func testOneClaimPerTurn() {
        // Nobody claims: every entry at the trigger is asked, in order.
        var asked: [PhoneIntentEntry] = []
        PhoneIntentChain.run(at: .reply, claimed: { false }, ask: { asked.append($0) })
        XCTAssertEqual(asked, PhoneIntentChain.order)
        // The calendar claims the turn: nothing after it is asked.
        asked = []
        var claimed = false
        PhoneIntentChain.run(at: .transcript, claimed: { claimed }, ask: { entry in
            asked.append(entry)
            if entry == .calendar { claimed = true }
        })
        XCTAssertEqual(asked, [.meetingBrief, .dayBrief, .calendar])
        // The leave question claims it: the weather and time card is not asked.
        asked = []
        claimed = false
        PhoneIntentChain.run(at: .reply, claimed: { claimed }, ask: { entry in
            asked.append(entry)
            if entry == .leave { claimed = true }
        })
        XCTAssertEqual(asked, [.meetingBrief, .dayBrief, .calendar, .capture, .leave])
        // An earlier trigger point claimed the turn: a later one asks nobody.
        asked = []
        PhoneIntentChain.run(at: .transcript, claimed: { true }, ask: { asked.append($0) })
        XCTAssertEqual(asked, [])
        // A tool call asks the calendar's pattern only.
        asked = []
        PhoneIntentChain.run(at: .toolCall, claimed: { false }, ask: { asked.append($0) })
        XCTAssertEqual(asked, [.meetingBrief, .dayBrief, .calendar, .capture])
    }

    func testClaimQueryAsksVoiceCommandsFirstThenTheEntriesInOrder() {
        // The first entry, in order, whose parser matches; the parsers after it are not asked.
        var asked: [PhoneIntentEntry] = []
        let first = PhoneIntentChain.claimant(of: "words", voiceCommand: { _ in false }, matches: { entry, _ in
            asked.append(entry)
            return entry == .leave || entry == .phoneIntentCard
        })
        XCTAssertEqual(first, .entry(.leave))
        XCTAssertEqual(asked, [.meetingBrief, .dayBrief, .calendar, .capture, .leave])
        XCTAssertEqual(PhoneIntentChain.claimant(of: "words", voiceCommand: { _ in false },
                                                 matches: { entry, _ in entry == .calendar || entry == .leave }), .entry(.calendar))
        // A voice command wins over every entry.
        XCTAssertEqual(PhoneIntentChain.claimant(of: "words", voiceCommand: { _ in true }, matches: { _, _ in true }), .voiceCommand)
        // Nobody: the model answers it.
        XCTAssertNil(PhoneIntentChain.claimant(of: "words", voiceCommand: { _ in false }, matches: { _, _ in false }))
        // Every parser sees the words as he said them.
        var seen: Set<String> = []
        _ = PhoneIntentChain.claimant(of: "When should I leave?", voiceCommand: { seen.insert($0); return false },
                                      matches: { _, words in seen.insert(words); return false })
        XCTAssertEqual(seen, ["When should I leave?"])
    }

    func testTheFallbackSkipsAreOneOrInTheChainsOrder() {
        XCTAssertEqual(PhoneIntentChain.fallbackHold { $0 == .leave || $0 == .calendar }, .calendar)
        XCTAssertEqual(PhoneIntentChain.fallbackHold { $0 == .leave }, .leave)
        XCTAssertNil(PhoneIntentChain.fallbackHold { _ in false })
    }

    // MARK: - Source pins

    private var app: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("AsterPocket")
    }

    /// A file's code: comment lines and trailing comments left out, so a comment naming a call never counts as the call.
    private func code(_ path: String) throws -> String {
        try String(contentsOf: app.appendingPathComponent(path), encoding: .utf8).components(separatedBy: "\n")
            .compactMap { line -> String? in
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { return nil }
                if let range = line.range(of: " // ") { return String(line[..<range.lowerBound]) }
                return line
            }.joined(separator: "\n")
    }

    /// The text from `start` up to (not including) the first `end` after it.
    private func slice(_ text: String, from start: String, to end: String) throws -> String {
        let from = try XCTUnwrap(text.range(of: start), "no \(start)")
        let to = try XCTUnwrap(text.range(of: end, range: from.upperBound..<text.endIndex), "no \(end) after \(start)")
        return String(text[from.lowerBound..<to.lowerBound])
    }

    /// Where `needle` first starts in `text`, as an offset (fails the test when it is missing).
    private func at(_ needle: String, in text: String) throws -> Int {
        let range = try XCTUnwrap(text.range(of: needle), "no \(needle)")
        return text.distance(from: text.startIndex, to: range.lowerBound)
    }

    private func count(_ needle: String, in text: String) -> Int { text.components(separatedBy: needle).count - 1 }

    /// schedule.json: one call per trigger point (a tool call, the reply's first words after r2's guard, the transcript), and
    /// the entries are called from the chain only, so a feature that joins edits one place.
    func testEachTriggerPointMakesExactlyOneChainCall() throws {
        let events = try code("Conversation/ConversationController+Events.swift")
        XCTAssertEqual(count("runPhoneIntentChain(", in: events), 3)
        // A real tool call: once it marked the turn addressed.
        let toolCall = try slice(events, from: "if call.name != AsterTool.waitForUser.rawValue {", to: "}")
        XCTAssertEqual(count("runPhoneIntentChain(.toolCall)", in: toolCall), 1)
        XCTAssertLessThan(try at("markAddressed()", in: toolCall), try at("runPhoneIntentChain(.toolCall)", in: toolCall))
        // The reply's first words: after r2's scripted-line guard has seen them.
        let reply = try slice(events, from: "case .outputTranscriptDelta(let rid, let delta):", to: "case .outputTranscriptDone")
        XCTAssertTrue(reply.contains("if first { runPhoneIntentChain(.reply) }"), reply)
        XCTAssertLessThan(try at("tools.checkScriptedReply(", in: reply), try at("runPhoneIntentChain(.reply)", in: reply))
        // The transcript: once it is the turn's own words, before the cut-off re-runs are settled.
        let transcript = try slice(events, from: "func handleWearerTranscript(", to: "func markAddressed()")
        XCTAssertEqual(count("runPhoneIntentChain(.transcript)", in: transcript), 1)
        XCTAssertLessThan(try at("currentTurnUtterance = (text, t, itemId)", in: transcript),
                          try at("runPhoneIntentChain(.transcript)", in: transcript))
        XCTAssertLessThan(try at("runPhoneIntentChain(.transcript)", in: transcript),
                          try at("resolveDroppedReruns(itemId: itemId, transcript: text)", in: transcript))
        // The entries are called from the chain only.
        let chain = try code("Conversation/ConversationController+IntentChain.swift")
        let conversation = try FileManager.default.contentsOfDirectory(at: app.appendingPathComponent("Conversation"),
                                                                       includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(conversation.count, 10)
        // Wave 2 capture C10 filled the capture slot (its declined path shares the decision, never this entry).
        for call in ["maybeHandleCalendarIntent(trigger: trigger.rawValue)", "maybeHandleCaptureIntent(trigger: trigger.rawValue)",
                     "maybePresentLeaveIntentCard(trigger: trigger.rawValue)", "maybePresentPhoneIntentCard()"] {
            XCTAssertEqual(count(call, in: chain), 1, call)
            let name = String(call.prefix { $0 != "(" }) + "("
            for file in conversation where file.lastPathComponent != "ConversationController+IntentChain.swift" {
                let text = try code("Conversation/" + file.lastPathComponent)
                XCTAssertEqual(count(name, in: text) - count("func " + name, in: text), 0,
                               "\(file.lastPathComponent) calls \(name) outside the chain")
            }
        }
    }

    /// schedule.json: the responseDone fallback skips go through one OR'd helper, in the chain's order.
    func testTheFallbackSkipsGoThroughTheOneHelper() throws {
        let events = try code("Conversation/ConversationController+Events.swift")
        let done = try slice(events, from: "private func responseDone(", to: "static func isWearerOrigin(")
        let hold = try at("if let hold = phoneCardHold(responseId: responseId) {", in: done)
        XCTAssertLessThan(hold, try at("IncompleteReply.applies(", in: done))
        XCTAssertLessThan(hold, try at("presentFallbackCard(responseId:", in: done))
        XCTAssertTrue(done.contains("\"reason\": .string(hold.fallbackReason)"), done)
        XCTAssertFalse(done.contains("CalendarSpeech.isPhoneLine"), "the calendar's hold lives in the helper")
        let chain = try code("Conversation/ConversationController+IntentChain.swift")
        let helper = try slice(chain, from: "func phoneCardHold(responseId: String?) -> PhoneIntentEntry? {", to: "\n    }\n")
        XCTAssertTrue(helper.contains("PhoneIntentChain.fallbackHold"), helper)
    }

    /// The +ToolDelegate row: the keep rules in toolRouterPresentCard follow the chain's order.
    func testTheKeepRulesFollowTheChainsOrder() throws {
        let delegate = try code("Conversation/ConversationController+ToolDelegate.swift")
        let present = try slice(delegate, from: "func toolRouterPresentCard(_ args: ShowCardArgs, callId: String, unsureEvidence:",
                                to: "var context = lc.validationContext(now: now)")
        let calendar = try at("\"calendar_kept\"", in: present)
        let capture = try at("\"capture_kept\"", in: present)   // Wave 2 capture C10
        let leave = try at("\"leave_kept\"", in: present)
        let phone = try at("\"phone_intent_kept\"", in: present)
        XCTAssertLessThan(calendar, capture)
        XCTAssertLessThan(capture, leave)
        XCTAssertLessThan(leave, phone)
    }
}
