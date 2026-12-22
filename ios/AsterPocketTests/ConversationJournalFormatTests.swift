// s1023 journal J1/J7: the journal's schema v1 (Conversation/Logic/ConversationJournalFormat.swift). Every value here is
// made up; nothing comes from a real conversation.

import XCTest

final class ConversationJournalFormatTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_793_000_000)

    private func decode(_ line: Data) throws -> [String: JSONValue] {
        try XCTUnwrap(JSONValue.decode(line)?.objectValue)
    }

    func testHeaderNamesConversationRunAndBuild() throws {
        let id = UUID(uuidString: "0F3A2B1C-0000-4000-8000-000000000001")!
        let f = JournalRecord.header(conversation: id, started: at, source: "live", run: "boot-fx000001",
                                     build: ["uuid": "aaaabbbb-0000-0000-0000-000000000000", "date": "2026-10-22T09:00:00Z"],
                                     device: ["model": "iPhone18,1"], settings: ["vad": "semanticAuto"])
        XCTAssertEqual(f["t"], "header")
        XCTAssertEqual(f["v"], .int(1))
        XCTAssertEqual(f["conversation"]?.stringValue, id.uuidString)
        XCTAssertEqual(f["run"], "boot-fx000001")
        XCTAssertEqual(f["source"], "live")
        XCTAssertEqual(f["build"]?["uuid"], "aaaabbbb-0000-0000-0000-000000000000")
        XCTAssertEqual(f["started"]?.stringValue, JournalTime.iso(at))
        XCTAssertNil(f["after"])
    }

    func testEveryRecordIsOneJSONLineWithTypeTimeAndSeq() throws {
        let records: [JournalFields] = [
            JournalRecord.you(text: "How much is a flat white at Pret?", item: "item_fx1", addressed: true, late: false,
                              sideTalk: false, kind: .clear, sealed: []),
            JournalRecord.aster(text: "It is about four pounds.", response: "resp_fx1", textOnly: false, sealed: []),
            JournalRecord.end(records: 3, dropped: 0),
        ]
        var previous = -1
        for (i, fields) in records.enumerated() {
            let line = JournalRecord.line(fields, at: at.addingTimeInterval(Double(i)), seq: i + 1, pseq: 400 + UInt64(i))
            XCTAssertEqual(line.last, 0x0A)
            XCTAssertEqual(line.filter { $0 == 0x0A }.count, 1, "one line per record")
            let decoded = try decode(line)
            XCTAssertNotNil(decoded["t"]?.stringValue)
            let seq = try XCTUnwrap(decoded["seq"]?.intValue)
            XCTAssertGreaterThan(seq, previous)
            previous = seq
            let stamp = try XCTUnwrap(decoded["at"]?.stringValue)
            XCTAssertTrue(stamp.hasSuffix("Z") && stamp.contains("."), stamp)
            XCTAssertEqual(JournalTime.parse(stamp).map { $0.timeIntervalSince1970.rounded() },
                           at.addingTimeInterval(Double(i)).timeIntervalSince1970.rounded())
            XCTAssertEqual(decoded["pseq"], .int(400 + i))
        }
    }

    func testWearerRecordKeepsItemAddressedLateAndSideTalk() throws {
        let f = JournalRecord.you(text: "and the one near the station", item: "item_fx2", addressed: false, late: true,
                                  sideTalk: true, kind: .clear, spoke: "2026-10-23T10:00:03.010Z",
                                  spokeEnd: "2026-10-23T10:00:05.200Z", sealed: [])
        XCTAssertEqual(f["item"], "item_fx2")
        XCTAssertEqual(f["addressed"], .bool(false))
        XCTAssertEqual(f["late"], .bool(true))
        XCTAssertEqual(f["side_talk"], .bool(true))
        XCTAssertEqual(f["spoke"], "2026-10-23T10:00:03.010Z")
        XCTAssertEqual(f["spoke_end"], "2026-10-23T10:00:05.200Z")
        XCTAssertEqual(f["text"], "and the one near the station")
    }

    /// Critique C1 (c): a late line whose turn was never answered is "unknown", not "not addressed".
    func testLateLineOfACancelledTurnIsWrittenWithUnknownAddressed() throws {
        let f = JournalRecord.you(text: "a long request that a short fragment cut in two", item: "item_a", addressed: nil,
                                  late: true, sideTalk: false, kind: .clear, sealed: [])
        XCTAssertEqual(f["addressed"], .null)
        XCTAssertEqual(f["late"], .bool(true))
    }

    func testToolArgumentsAreParsedMaskedAndBounded() throws {
        let args = #"{"query":"what is the door code 4471 for the flat","label":"Door"}"#
        let f = JournalRecord.tool(name: "quick_search", call: "call_fx1", response: "resp_fx1", arguments: args,
                                   output: ["status": "started", "note": "The answer arrives in a few seconds."], ms: 5.14,
                                   muted: false, isPrivate: false, sealed: [])
        let query = try XCTUnwrap(f["args"]?["query"]?.stringValue)
        XCTAssertFalse(query.contains("4471"), query)
        XCTAssertTrue(query.contains(MemoryMasking.sealedToken), query)
        XCTAssertEqual(f["args"]?["label"], "Door")
        XCTAssertEqual(f["ok"], .bool(true))
        XCTAssertEqual(f["ms"], .double(5.1))
        XCTAssertEqual(f["out"]?["status"], "started")
        // Bounded: a huge argument is cut and marked.
        let big = #"{"query":""# + String(repeating: "word ", count: 2_000) + #""}"#
        let b = JournalRecord.tool(name: "research", call: "call_fx2", response: nil, arguments: big, output: [:], ms: 1,
                                   muted: true, isPrivate: false, sealed: [])
        XCTAssertEqual(b["truncated"], .bool(true))
        XCTAssertEqual(b["muted"], .bool(true))
        let encoded = (b["args"] ?? b["args_raw"] ?? .null).encodedData()
        XCTAssertLessThanOrEqual(encoded.count, JournalSchema.maxArgs + 16)
    }

    func testUnparseableArgumentsKeepAMaskedRawCopy() {
        let f = JournalRecord.tool(name: "look", call: "call_fx3", response: nil, arguments: "not json, pin 9921",
                                   output: [:], ms: 2, muted: false, isPrivate: false, sealed: [])
        XCTAssertNil(f["args"])
        let raw = f["args_raw"]?.stringValue ?? ""
        XCTAssertTrue(raw.hasPrefix("not json"), raw)
        XCTAssertFalse(raw.contains("9921"), raw)
    }

    func testCompactOutputKeepsCodesAndDropsMemoryTexts() {
        let recall: JSONValue = ["ok": true, "count": 2, "delivery": "lens",
                                 "items": [["text": "Bike lock is blue"], ["text": "Gym on Tuesdays"]],
                                 "note": "Say: you have two notes about this.", "kind": "fact"]
        let out = JournalToolOutput.compact(name: "recall", output: recall, sealed: [])
        XCTAssertEqual(out["count"], .int(2))
        XCTAssertEqual(out["items_n"], .int(2))
        XCTAssertEqual(out["delivery"], "lens")
        XCTAssertNil(out["items"])
        XCTAssertNil(out["note"], "memory tools never keep their note (critique C6)")
        XCTAssertFalse(out.encodedString().contains("Bike"))
        // Any other tool keeps its note (a fixed phone line).
        let card = JournalToolOutput.compact(name: "show_card", output: ["shown": false, "reason": "invalid", "note": "Try again"],
                                             sealed: [])
        XCTAssertEqual(card["reason"], "invalid")
        XCTAssertEqual(card["note"], "Try again")
    }

    func testMemoryToolNoteIsNotKept() {
        let saved: JSONValue = ["saved": true, "memory_id": "m3", "note": "Say exactly: \"Saved: locker is by the window\""]
        let out = JournalToolOutput.compact(name: "remember", output: saved, sealed: [])
        XCTAssertEqual(out["saved"], .bool(true))
        XCTAssertNil(out["note"])
        XCTAssertFalse(out.encodedString().contains("window"))
    }

    func testSearchResultSummaryKeepsAnswerFactsNumbersAndProvider() throws {
        var r = QuickSearchResult(answer: "Return tickets start at £89 in 2026, about £120 with a railcard.",
                                  facts: ["Cheapest · £89", "Flexible · £120", "Operator · Northern"], unsure: false,
                                  sources: [QuickSource(id: "s1", title: "Rail site", url: "https://www.example.com/trains", feed: nil)],
                                  live: false, searched: true, model: "stub", serviceTier: "fast", elapsedMs: 4_500)
        r.provider = "gemini"
        r.fact = QuickFact(value: "£89", label: "Cheapest return")
        r.arms = [QuickArm(arm: "gemini", ms: 4_400, gate: "pass"), QuickArm(arm: "openai", ms: nil, gate: "abandoned")]
        let f = JournalRecord.result(call: "call_fx4", query: "trains Leeds to York", result: r, sealed: [])
        XCTAssertEqual(f["provider"], "gemini")
        XCTAssertEqual(f["server_ms"], .int(4_500))
        XCTAssertEqual(f["unsure"], .bool(false))
        XCTAssertEqual(f["facts"]?.arrayValue?.count, 3)
        XCTAssertEqual(f["fact"]?["value"], "£89")
        let numbers = try XCTUnwrap(f["numbers"]?.arrayValue).compactMap(\.stringValue)
        XCTAssertTrue(numbers.contains { $0.contains("89") }, "\(numbers)")
        XCTAssertFalse(numbers.contains("2026"), "a year alone is not a number")
        XCTAssertEqual(f["sources"]?.arrayValue?.first?["domain"], "www.example.com")
        XCTAssertEqual(f["arms"]?.arrayValue?.count, 2)
    }

    func testMirrorKeepsOnlyListedEventsAndKeys() {
        let connected = JournalMirror.fields(ev: "conv_connected", data: ["kind": "renewal", "limit_s": 900,
                                                                           "call_id": "rtc_secretish", "route": ["inputs": []]])
        XCTAssertEqual(connected?["kind"], "renewal")
        XCTAssertEqual(connected?["limit_s"], .int(900))
        XCTAssertNil(connected?["call_id"])
        XCTAssertNil(connected?["route"])
        XCTAssertNil(JournalMirror.fields(ev: "audio_levels", data: ["in": 0.3]))
        XCTAssertNil(JournalMirror.fields(ev: "journal_begin", data: ["conv": "0f3a2b1c"]))
        XCTAssertNil(JournalMirror.fields(ev: "made_up_event", data: [:]))
        let startError = JournalMirror.fields(ev: "conv_start_error", data: ["code": "transport", "error": "free text"])
        XCTAssertEqual(startError?["code"], "transport")
        XCTAssertNil(startError?["error"], "never the free description")
        // r2 follow-up: a swap's resume decision reaches the pulled conversation.
        let swap = JournalMirror.fields(ev: "conv_renew", data: ["phase": "swap", "resumed_turn": false,
                                                                 "resume_skipped": "no_words", "ask_again": true])
        XCTAssertEqual(swap?["resume_skipped"], "no_words")
        XCTAssertEqual(swap?["ask_again"], .bool(true))
    }

    func testReplyPhaseToolResultIsNotMirroredButResearchPhaseIs() {
        XCTAssertNil(JournalMirror.fields(ev: "tool_result", data: ["phase": "reply", "ok": true]))
        XCTAssertEqual(JournalMirror.fields(ev: "tool_result", data: ["phase": "research", "ok": false, "error": "timeout"])?["error"],
                       "timeout")
    }

    // Wave 2 leave-now L18 (docs/wave2/leave-now-design.md §9): a leave card and a phone alert are mirrored, codes
    // only. The mirror writes into the open conversation, so this covers the cards inside one. History drops a card
    // when no conversation is current, so resting-frame cards and the alerts outside a conversation are only in the
    // probe log.
    func testLeaveEventsMirroredWithCodesOnly() throws {
        // Text no leave event carries. Were one ever logged with it, the journal would still keep none of it.
        let text: JournalFields = ["title": "ML lecture", "place": "Bush House", "station": "Temple",
                                   "line": "District", "summary": "Leave by 9:41", "query": "when should I leave",
                                   "lat": 51.5, "lon": -0.1]
        func mirrored(_ ev: String, _ data: JournalFields) throws -> JournalFields {
            try XCTUnwrap(JournalMirror.fields(ev: ev, data: data.merging(text) { kept, _ in kept }), ev)
        }
        // A proactive send and what it did (LeaveNowController.logCard, critique A1).
        let send: JournalFields = ["kind": "heads_up", "path": "conversation", "decision": "lens", "sent": true,
                                   "reason": .null, "engaged": true, "alert_kept": false, "day_used": 2, "trip_used": 1]
        XCTAssertEqual(try mirrored("leave_card", send), send)
        // A wait, a card leaving the lens, and the card he asked for with its one in-place update.
        let hold: JournalFields = ["kind": "change", "path": "conversation", "decision": "hold", "why": "floor",
                                   "held_s": 30]
        XCTAssertEqual(try mirrored("leave_card", hold), hold)
        let cleared: JournalFields = ["kind": "heads_up", "path": "conversation", "cleared": "done", "dismissed": true]
        XCTAssertEqual(try mirrored("leave_card", cleared), cleared)
        let asked: JournalFields = ["kind": "asked", "path": "asked", "update": true, "sent": false, "reason": "gone"]
        XCTAssertEqual(try mirrored("leave_card", asked), asked)
        // The phone alert (LeaveNotifier.apply) and a failed add.
        let notice: JournalFields = ["op": "schedule", "kind": "heads_up", "lead_s": 600, "auth": "time_sensitive",
                                     "sound": false]
        XCTAssertEqual(try mirrored("leave_notice", notice), notice)
        let failed: JournalFields = ["op": "add_failed", "code": 1]
        XCTAssertEqual(try mirrored("leave_notice", failed), failed)
        // Codes only: every kept key is a code, a count, a flag or seconds, and a new key is journaled only once it is
        // listed here.
        XCTAssertEqual(JournalMirror.allow["leave_card"], ["kind", "path", "decision", "why", "held_s", "sent",
                                                           "reason", "engaged", "alert_kept", "day_used", "trip_used",
                                                           "cleared", "dismissed", "update"])
        XCTAssertEqual(JournalMirror.allow["leave_notice"], ["op", "kind", "lead_s", "auth", "sound", "code"])
        // Only the cards and the alerts: the feature's other events stay in the probe log.
        for ev in ["leave_state", "leave_trips", "leave_place", "leave_fix", "leave_eta", "leave_tfl", "leave_plan",
                   "leave_voice", "leave_search_shortcut"] {
            XCTAssertNil(JournalMirror.fields(ev: ev, data: ["op": "request", "ok": true]), ev)
        }
    }

    // Wave 2 capture C8 (docs/wave2/capture-design.md §7, critique m20): one `capture_done` line per capture run is mirrored
    // into the journal, codes and milliseconds only, so pull_conversations.py shows each outcome beside the lines. Never a
    // title, a date, a place or the wearer's words; the run's other events stay in the probe log.
    func testCaptureDoneMirroredCodesOnly() throws {
        let text: JournalFields = ["title": "Northbridge Hackathon", "place": "Shoreditch Town Hall", "date": "2026-10-31",
                                   "when": "Sat 31 Oct 10:00", "words": "add this poster to my calendar"]
        let done: JournalFields = ["id": "e_run_1a2b3c4d", "outcome": "added", "total_ms": 6_412.5, "card_ms": 5_980.0]
        XCTAssertEqual(JournalMirror.fields(ev: "capture_done", data: done.merging(text) { kept, _ in kept }), done)
        let pending: JournalFields = ["id": "e_run_5e6f7a8b", "outcome": "pending", "total_ms": 21_004.0]
        XCTAssertEqual(JournalMirror.fields(ev: "capture_done", data: pending), pending, "no card_ms without a card")
        XCTAssertEqual(JournalMirror.allow["capture_done"], ["id", "outcome", "total_ms", "card_ms"])
        for ev in ["capture_start", "capture_still", "capture_read", "capture_card", "capture_pinch", "capture_write",
                   "capture_undo", "capture_pending", "capture_memory", "capture_refused", "capture_inbox"] {
            XCTAssertNil(JournalMirror.fields(ev: ev, data: ["outcome": "added", "ok": true]), ev)
        }
    }

    // Wave 2 fast answers FA1-6 (design §5.10, critique B's journal note): one row per lookup turn, the model's call
    // adopting a speculative search and an adopted search's one fallback are mirrored, codes only. The adopted answer is
    // journaled under the model's query; his searched words never are, so fast_adopt is the review's only link. An
    // adoption and a fallback belong to the conversation of the call they name.
    func testFastRowsMirroredCodesOnly() throws {
        // Text no fast event carries. Were one ever logged with it, the journal would still keep none of it.
        let text: JournalFields = ["query": "bench cafe closing time today", "utterance": "Aster, what time does it close?",
                                   "text": "what time does the bench cafe close today", "answer": "It closes at 5 pm."]
        func mirrored(_ ev: String, _ data: JournalFields) throws -> JournalFields {
            try XCTUnwrap(JournalMirror.fields(ev: ev, data: data.merging(text) { kept, _ in kept }), ev)
        }
        let turn: JournalFields = ["path": "inflight", "preamble": true, "s_to_card_ms": 4410, "s_to_answer_ms": 5300,
                                   "eos_to_answer_ms": 5900, "fire_before_s_ms": -450, "spec_ms": 3770, "server_ms": 3330,
                                   "provider": "gemini", "transcript_ms": 450, "first_delta_lead_ms": 120,
                                   "query_len": 29, "freshness": "day_relative"]
        XCTAssertEqual(try mirrored("fast_turn", turn), turn)
        let timedOut: JournalFields = ["path": "none", "preamble": false, "s_to_answer_ms": .null, "provider": .null]
        XCTAssertEqual(try mirrored("fast_turn", timedOut), timedOut, "nulls are kept as nulls")
        let adopt: JournalFields = ["call_id": "call_fa", "spec": 4, "state": "ready", "reverse": 100, "lead_ms": 820,
                                    "age_ms": 300, "same_item": true]
        XCTAssertEqual(try mirrored("fast_adopt", adopt), adopt)
        let fallback: JournalFields = ["call_id": "call_fb", "spec": 9, "why": "transport"]
        XCTAssertEqual(try mirrored("fast_fallback", fallback), fallback)

        // The kept keys are exactly what the app logs: the meter's fast_turn, and fast_adopt's and fast_fallback's
        // builders (a new key is journaled only once it is listed here).
        let record = FastTurnRecord(path: .ready, preamble: true, sToCardMs: 1, sToAnswerMs: 2, eosToAnswerMs: 3,
                                    fireBeforeSMs: 4, specMs: 5, serverMs: 6, provider: .gemini, transcriptMs: 7,
                                    firstDeltaLeadMs: 8, queryLen: 9, freshness: .other)
        XCTAssertEqual(JournalMirror.allow["fast_turn"], Set(record.probe.data.keys))
        XCTAssertEqual(JournalMirror.allow["fast_adopt"],
                       Set(FastProbe.adopt(callId: ProbeId("call_1"), spec: 1, state: .ready, reverse: 100, leadMs: 1,
                                           ageMs: 1, sameItem: true).data.keys))
        XCTAssertEqual(JournalMirror.allow["fast_fallback"],
                       Set(FastProbe(.fallback).with(.callId, ProbeId("call_1")).with(.spec, 1)
                            .with(.why, ProbeCode("transport")).data.keys))
        XCTAssertEqual(JournalMirror.allow["fast_adopt"], ["call_id", "spec", "state", "reverse", "lead_ms", "age_ms",
                                                           "same_item"])
        XCTAssertEqual(JournalMirror.allow["fast_fallback"], ["call_id", "spec", "why"])
        XCTAssertTrue(JournalMirror.callBound.isSuperset(of: ["fast_adopt", "fast_fallback"]), "the call's conversation")
        XCTAssertFalse(JournalMirror.callBound.contains("fast_turn"), "no call id of its own: the open conversation")
        // Only these three: the feature's other events stay in the probe log.
        for ev in ["fast_fire", "fast_skip", "fast_result", "fast_miss", "fast_cancel", "fast_image", "fast_ack_skipped"] {
            XCTAssertNil(JournalMirror.fields(ev: ev, data: ["spec": 1, "reason": "claimed"]), ev)
        }
    }

    func testSpeechAndAudioTimingFeedsSpokeAndAudioAtButIsNotWritten() {
        XCTAssertEqual(JournalMirror.timing(ev: "rt_server", data: ["type": "input_audio_buffer.speech_started", "item_id": "item_a"]),
                       .speechStarted(item: "item_a"))
        XCTAssertEqual(JournalMirror.timing(ev: "rt_server", data: ["type": "output_audio_buffer.started", "response_id": "resp_a"]),
                       .audioStarted(response: "resp_a"))
        XCTAssertEqual(JournalMirror.timing(ev: "tool_response_origin", data: ["origin": "phone:tools", "response_id": "resp_b"]),
                       .origin(response: "resp_b", spoken: false))
        XCTAssertNil(JournalMirror.timing(ev: "rt_server", data: ["type": "response.output_audio_transcript.delta"]))
        XCTAssertNil(JournalMirror.fields(ev: "rt_server", data: ["type": "input_audio_buffer.speech_started"]),
                     "server events are never written as records")
    }

    func testFileNameSortsByStartAndCarriesTheId() {
        let id = UUID(uuidString: "4F3A2B1C-0000-4000-8000-000000000002")!
        let name = JournalFileName.make(started: at, id: id)
        XCTAssertTrue(name.hasPrefix("conv-"))
        XCTAssertTrue(name.hasSuffix("-4f3a2b1c.jsonl"), name)
        XCTAssertEqual(JournalFileName.parse(name)?.id8, "4f3a2b1c")
        let later = JournalFileName.make(started: at.addingTimeInterval(3_600), id: UUID())
        XCTAssertLessThan(name, later)
        XCTAssertNil(JournalFileName.parse(".journal-state.json"))
        XCTAssertNil(JournalFileName.parse("conv-garbage.jsonl"))
    }

    func testLongTextIsTruncatedAndMarked() {
        let f = JournalRecord.aster(text: String(repeating: "a", count: 5_000), response: nil, textOnly: true, sealed: [])
        XCTAssertEqual(f["text"]?.stringValue?.count, JournalSchema.maxText)
        XCTAssertEqual(f["truncated"], .bool(true))
        XCTAssertEqual(f["mode"], "text")
    }

    func testDroppedCallKeepsItsArgumentsAndReason() {
        let f = JournalRecord.droppedCall(name: "research", call: "call_fx5", response: "resp_fx5",
                                          arguments: #"{"query":"trains from Leeds to York on 12 March"}"#,
                                          reason: "response_cancelled", isPrivate: false, sealed: [])
        XCTAssertEqual(f["t"], "call")
        XCTAssertEqual(f["dropped"], "response_cancelled")
        XCTAssertEqual(f["args"]?["query"], "trains from Leeds to York on 12 March")
    }

    func testForgottenNoteRedactsOnlyGroundingFields() {
        let line: JournalFields = ["t": "you", "text": "my bike lock is the blue one by the gate", "seq": 4]
        let other: JournalFields = ["t": "you", "text": "what is the weather tomorrow", "seq": 5]
        let red = JournalForget.redact(line, note: "Bike lock is the blue one by the gate")
        XCTAssertEqual(red?["text"]?.stringValue, JournalSchema.forgottenToken)
        XCTAssertEqual(red?["forgotten"], .bool(true))
        XCTAssertNil(JournalForget.redact(other, note: "Bike lock is the blue one by the gate"))
    }

    /// s1023 review: the forget turn rule over records in order (a late line never moves the turn, side talk never ends
    /// it; a result of a call made in a forgotten turn is forgotten after the next wearer line too; the Undo clears the
    /// turn and its calls).
    func testForgetTurnsTakeTheTurnAndItsLookupsWithTheWearerLine() {
        let note = JournalForgetTurns.Note(fingerprint: "fp1", text: "Bike lock is the blue one by the gate")
        var turns = JournalForgetTurns()
        let you: JournalFields = ["t": "you", "text": "my bike lock is the blue one by the gate", "late": false]
        let echo: JournalFields = ["t": "aster", "text": "Noted, the blue one."]
        let ask: JournalFields = ["t": "tool", "name": "quick_search", "call": "c1", "args": ["query": "lock shops"],
                                  "out": ["status": "started", "note": "Say one line about the shops."]]
        let late: JournalFields = ["t": "you", "text": "an earlier line heard late", "late": true]
        let next: JournalFields = ["t": "you", "text": "what time is it", "late": false]
        let result: JournalFields = ["t": "result", "call": "c1", "query": "lock shops", "answer": "Two shops nearby.",
                                     "facts": ["Open till 6"], "fact": ["value": "2", "label": "Shops"], "numbers": ["6"],
                                     "sources": [["title": "Lock shops", "domain": "example.org"]]]
        let side: JournalFields = ["t": "you", "text": "one second, talking to Sam", "late": false, "side_talk": true]
        XCTAssertEqual(turns.apply(you, notes: [note])?.note, "fp1")
        XCTAssertNil(turns.apply(side, notes: [note]), "side talk is checked on its own")
        XCTAssertEqual(turns.turnNote, "fp1", "and never ends the forgotten turn")
        XCTAssertEqual(turns.apply(echo, notes: [note])?.fields["text"]?.stringValue, JournalSchema.forgottenToken)
        let shownAsk = turns.apply(ask, notes: [note])?.fields
        XCTAssertEqual(shownAsk?["args"]?["query"]?.stringValue, JournalSchema.forgottenToken)
        XCTAssertEqual(shownAsk?["out"]?["status"], "started", "codes stay")
        XCTAssertEqual(shownAsk?["out"]?["note"]?.stringValue, JournalSchema.forgottenToken)
        XCTAssertEqual(turns.apply(late, notes: [note])?.fields, nil, "a late line is checked on its own only")
        XCTAssertNotNil(turns.turnNote, "and never ends the turn")
        XCTAssertNil(turns.apply(next, notes: [note]), "a clear wearer line starts a clear turn")
        XCTAssertNil(turns.turnNote)
        let r = turns.apply(result, notes: [note])?.fields
        for key in ["query", "answer"] { XCTAssertEqual(r?[key]?.stringValue, JournalSchema.forgottenToken, key) }
        XCTAssertEqual(r?["facts"], .array([.string(JournalSchema.forgottenToken)]))
        XCTAssertEqual(r?["fact"]?["value"]?.stringValue, JournalSchema.forgottenToken)
        XCTAssertEqual(r?["sources"]?.arrayValue?.first?["domain"], "example.org")
        XCTAssertEqual(r?["forgotten"], .bool(true))
        // The Undo: the turn's lookups are clear again.
        turns.undo("fp1")
        XCTAssertFalse(turns.isActive)
        XCTAssertNil(turns.apply(result, notes: []))
        // A rewrite pass's open turn carries into the live conversation.
        var pass = JournalForgetTurns()
        _ = pass.apply(you, notes: [note])
        var live = JournalForgetTurns()
        live.adopt(pass)
        XCTAssertEqual(live.apply(echo, notes: [])?.note, "fp1")
    }

    func testMemoryCardsKeepKindSentAndLengthOnly() {
        for kind in ["memory", "memory_saved", "memory_recalled", "memory_forgotten"] {
            let f = JournalRecord.card(kind: kind, summary: "Gym is on Tuesdays", sent: true, sealed: [])
            XCTAssertNil(f["summary"], kind)
            XCTAssertEqual(f["len"], .int(18), kind)
            XCTAssertEqual(f["kind"]?.stringValue, kind)
        }
        XCTAssertEqual(JournalRecord.card(kind: "memo", summary: "Memo · 2 min", sent: true, sealed: [])["summary"], "Memo · 2 min")
    }
}
