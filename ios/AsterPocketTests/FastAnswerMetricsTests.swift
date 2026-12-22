// Wave 2 fast answers FA0-1 (docs/wave2/fast-answers-design.md §5.6 and §8, critique A13 and A14): the fast_turn
// meter (one record per lookup turn, path none when nothing speculative ran, nulls after 30 s), its timings, and the
// typed probe builder every fast_* event goes through (FA1-5: fast_fallback, whose `why` is a validated `ProbeCode`;
// FA1-6: the speculative searches' events, one typed constructor each).
// Times are the controller's monotonic seconds; ids are synthetic. Nothing here is a phone, glasses or model measurement.

import XCTest

final class FastAnswerMetricsTests: XCTestCase {
    private static var iosRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func rules() throws -> FastAnswerRules { try XCTUnwrap(FastAnswerRules.load()) }

    /// The 13 fast_turn fields of the plan (FA0-1 notes), as logged.
    private static let turnKeys: Set<String> = [
        "path", "preamble", "s_to_card_ms", "s_to_answer_ms", "eos_to_answer_ms", "fire_before_s_ms", "spec_ms",
        "server_ms", "provider", "transcript_ms", "first_delta_lead_ms", "query_len", "freshness",
    ]

    /// pipeline_report.py's CODE pattern: what the report prints as a code rather than "other".
    private static func isCode(_ text: String) -> Bool {
        text.range(of: "^[a-z0-9][a-z0-9_.:-]{0,39}$", options: .regularExpression) != nil
    }

    // MARK: Path

    func testPathClassification() throws {
        // The rule: prefetch, then the adoption state, then whether a spec ran at all.
        XCTAssertEqual(FastPath.classify(specFired: false, adoption: nil, prefetchAnswered: false), FastPath.none)
        XCTAssertEqual(FastPath.classify(specFired: true, adoption: nil, prefetchAnswered: false), .miss)
        XCTAssertEqual(FastPath.classify(specFired: true, adoption: .ready, prefetchAnswered: false), .ready)
        XCTAssertEqual(FastPath.classify(specFired: true, adoption: .inflight, prefetchAnswered: false), .inflight)
        XCTAssertEqual(FastPath.classify(specFired: true, adoption: nil, prefetchAnswered: true), .prefetch)
        XCTAssertEqual(FastPath.classify(specFired: true, adoption: .ready, prefetchAnswered: true), .prefetch)
        XCTAssertEqual(FastPath.allCases.map(\.rawValue), ["none", "ready", "inflight", "miss", "prefetch"])

        // The same, worked out by the meter from the facts it recorded for one lookup turn.
        func record(_ facts: (inout FastTurnMeter) -> Void) -> FastTurnRecord? {
            var meter = FastTurnMeter(rules: nil)
            meter.speechStopped(itemId: "item_1", at: 100, localEndOfSpeech: 99.4)
            facts(&meter)
            let out = meter.answerAudio(callIds: ["call_1"], at: 106)
            XCTAssertLessThanOrEqual(out.count, 1)
            return out.first
        }
        let call: (inout FastTurnMeter) -> Void = {
            $0.modelCall(callId: "call_1", itemId: "item_1", at: 101.3, query: "pret flat white price", preamble: true)
        }
        XCTAssertEqual(record { call(&$0) }?.path, FastPath.none, "a model lookup with no spec")
        XCTAssertEqual(record {
            $0.specFired(itemId: "item_1", at: 100.5)
            $0.specReturned(itemId: "item_1", ms: 3800, serverMs: 3300, provider: .gemini)
            call(&$0)
        }?.path, .miss, "a spec ran; the model's call did not adopt it")
        XCTAssertEqual(record {
            $0.specFired(itemId: "item_1", at: 100.5)
            call(&$0)
            $0.adopted(callId: "call_1", state: .ready)
        }?.path, .ready)
        XCTAssertEqual(record {
            $0.specFired(itemId: "item_1", at: 100.5)
            call(&$0)
            $0.adopted(callId: "call_1", state: .inflight)
        }?.path, .inflight)
        XCTAssertNil(record { _ in }, "no model call: not a lookup turn")

        // Prefetch (FA-4): the model answered from the injected result, with no call of its own.
        var meter = FastTurnMeter(rules: nil)
        meter.speechStopped(itemId: "item_9", at: 200, localEndOfSpeech: 199.4)
        meter.specFired(itemId: "item_9", at: 198.9)
        meter.specReturned(itemId: "item_9", ms: 900, serverMs: 700, provider: .fast)
        let prefetch = try XCTUnwrap(meter.prefetchAnswered(itemId: "item_9", answerAt: 200.9, cardAt: 200.8))
        XCTAssertEqual(prefetch.path, .prefetch)
        XCTAssertEqual(prefetch.sToAnswerMs, 900)
        XCTAssertEqual(prefetch.sToCardMs, 800)
        XCTAssertEqual(prefetch.fireBeforeSMs, 1100)
        XCTAssertEqual(prefetch.provider, .fast)
        XCTAssertEqual(prefetch.serverMs, 700)
        XCTAssertFalse(prefetch.preamble)
        XCTAssertNil(prefetch.queryLen, "no model query")
        XCTAssertNil(meter.prefetchAnswered(itemId: "item_9", answerAt: 201, cardAt: nil), "written once")
        XCTAssertEqual(meter.tick(at: 300), [])
    }

    // MARK: One record per lookup turn

    func testNoneWrittenForEveryLookupTurn() throws {
        var meter = FastTurnMeter(rules: try rules())

        // Today's path: the model looks up, nothing speculative ran.
        meter.speechStopped(itemId: "item_1", at: 100, localEndOfSpeech: 99.4)
        meter.transcriptCompleted(itemId: "item_1", at: 100.45)
        meter.modelCall(callId: "call_1", itemId: "item_1", at: 101.27, query: "pret flat white price", preamble: true)
        meter.result(callId: "call_1", serverMs: 3330, provider: .gemini)
        meter.cardShown(callId: "call_1", at: 106.2)
        XCTAssertEqual(meter.tick(at: 106.5), [], "nothing before the answer audio or the timeout")
        let first = meter.answerAudio(callIds: ["call_1"], at: 107.4)
        XCTAssertEqual(first.count, 1)
        let none = try XCTUnwrap(first.first)
        XCTAssertEqual(none.path, FastPath.none)
        XCTAssertTrue(none.preamble)
        XCTAssertEqual(none.sToCardMs, 6200)
        XCTAssertEqual(none.sToAnswerMs, 7400)
        XCTAssertEqual(none.eosToAnswerMs, 8000)
        XCTAssertEqual(none.transcriptMs, 450)
        XCTAssertEqual(none.serverMs, 3330)
        XCTAssertEqual(none.provider, .gemini)
        XCTAssertNil(none.fireBeforeSMs)
        XCTAssertNil(none.specMs)
        XCTAssertNil(none.firstDeltaLeadMs, "no delta was seen")

        // Exactly once: the same call's later audio and a tick past the timeout add nothing.
        XCTAssertEqual(meter.answerAudio(callIds: ["call_1"], at: 109), [])
        XCTAssertEqual(meter.tick(at: 200), [])
        // A later call for the same wearer item (a retry) is still that one lookup turn.
        meter.modelCall(callId: "call_1b", itemId: "item_1", at: 110, query: "pret flat white price", preamble: false)
        XCTAssertEqual(meter.answerAudio(callIds: ["call_1b"], at: 114), [])

        // A reply with no lookup writes nothing.
        meter.speechStopped(itemId: "item_2", at: 300, localEndOfSpeech: nil)
        meter.transcriptCompleted(itemId: "item_2", at: 300.4)
        XCTAssertEqual(meter.answerAudio(callIds: [], at: 300.7), [])
        XCTAssertEqual(meter.tick(at: 340), [])

        // Siblings of one turn (two calls for one question) write one record; the next lookup turn writes its own.
        meter.speechStopped(itemId: "item_3", at: 400, localEndOfSpeech: 399.5)
        meter.modelCall(callId: "call_3a", itemId: "item_3", at: 401.3, query: "pret latte price", preamble: false)
        meter.modelCall(callId: "call_3b", itemId: "item_3", at: 401.3, query: "costa latte price", preamble: false)
        XCTAssertEqual(meter.answerAudio(callIds: ["call_3b"], at: 406).map(\.sToAnswerMs), [6000])
        XCTAssertEqual(meter.answerAudio(callIds: ["call_3a"], at: 407), [])

        // A call whose item is not known yet belongs to the latest wearer item that stopped within 30 s.
        meter.speechStopped(itemId: "item_4", at: 500, localEndOfSpeech: nil)
        meter.modelCall(callId: "call_4", itemId: nil, at: 501.2, query: "arsenal score", preamble: false)
        let fourth = meter.answerAudio(callIds: ["call_4"], at: 505)
        XCTAssertEqual(fourth.map(\.path), [FastPath.none])
        XCTAssertEqual(fourth.first?.sToAnswerMs, 5000)
        XCTAssertNil(fourth.first?.eosToAnswerMs, "no local end of speech")

        // A call long after any speech has no S, but is still one lookup turn with path none.
        meter.modelCall(callId: "call_5", itemId: nil, at: 600, query: "bitcoin price", preamble: false)
        let fifth = meter.answerAudio(callIds: ["call_5"], at: 604)
        XCTAssertEqual(fifth.map(\.path), [FastPath.none])
        XCTAssertNil(fifth.first?.sToAnswerMs)
        XCTAssertNil(fifth.first?.transcriptMs)
        XCTAssertEqual(meter.flush(), [])
    }

    // MARK: Timeout

    /// A lookup turn (its search began: the router's quick_start) with no answer audio is written 30 s after its call.
    func testTimeoutEmitsWithNulls() throws {
        var meter = FastTurnMeter(rules: try rules())
        meter.speechStopped(itemId: "item_1", at: 100, localEndOfSpeech: 99.4)
        meter.modelCall(callId: "call_1", itemId: "item_1", at: 101, query: "arsenal score", preamble: true)
        meter.searchStarted(callId: "call_1")
        XCTAssertEqual(meter.tick(at: 130.9), [], "not before 30 s after the call")
        let out = meter.tick(at: 131)
        XCTAssertEqual(out.count, 1)
        let record = try XCTUnwrap(out.first)
        XCTAssertEqual(record.path, FastPath.none)
        XCTAssertTrue(record.preamble)
        XCTAssertEqual(record.queryLen, 13)
        XCTAssertEqual(record.freshness, .newsLive)
        XCTAssertNil(record.sToCardMs)
        XCTAssertNil(record.sToAnswerMs)
        XCTAssertNil(record.eosToAnswerMs)
        XCTAssertNil(record.fireBeforeSMs)
        XCTAssertNil(record.specMs)
        XCTAssertNil(record.serverMs)
        XCTAssertNil(record.provider)
        XCTAssertNil(record.transcriptMs)
        XCTAssertNil(record.firstDeltaLeadMs)
        let logged = record.probe.data
        for key in ["s_to_card_ms", "s_to_answer_ms", "eos_to_answer_ms", "fire_before_s_ms", "spec_ms", "server_ms",
                    "transcript_ms", "first_delta_lead_ms", "provider"] {
            XCTAssertEqual(logged[key], JSONValue.null, key)
        }
        // Written once: the late answer audio, another tick and a flush add nothing.
        XCTAssertEqual(meter.answerAudio(callIds: ["call_1"], at: 140), [])
        XCTAssertEqual(meter.tick(at: 200), [])
        XCTAssertEqual(meter.flush(), [])

        // Facts that did arrive are kept: only the answer timings are null.
        var kept = FastTurnMeter(rules: try rules())
        kept.speechStopped(itemId: "item_2", at: 200, localEndOfSpeech: 199.5)
        kept.transcriptDelta(itemId: "item_2", at: 200.3)
        kept.transcriptCompleted(itemId: "item_2", at: 200.5)
        kept.modelCall(callId: "call_2", itemId: "item_2", at: 201.2, query: "boots closing time", preamble: false)
        kept.searchStarted(callId: "call_2")
        kept.cardShown(callId: "call_2", at: 205.2)
        XCTAssertEqual(kept.tick(at: 231.1), [])
        let late = try XCTUnwrap(kept.tick(at: 231.3).first)
        XCTAssertEqual(late.sToCardMs, 5200)
        XCTAssertEqual(late.transcriptMs, 500)
        XCTAssertEqual(late.firstDeltaLeadMs, 200)
        XCTAssertNil(late.sToAnswerMs)
        XCTAssertNil(late.eosToAnswerMs)

        // Teardown writes every open lookup turn once, the same way, and forgets the rest.
        var torn = FastTurnMeter(rules: nil)
        torn.speechStopped(itemId: "item_3", at: 300, localEndOfSpeech: nil)
        torn.modelCall(callId: "call_3", itemId: "item_3", at: 301, query: "tube strike", preamble: false)
        torn.searchStarted(callId: "call_3")
        let flushed = torn.flush()
        XCTAssertEqual(flushed.count, 1)
        XCTAssertNil(flushed.first?.sToAnswerMs)
        XCTAssertNil(flushed.first?.freshness, "no rules file: no freshness class")
        XCTAssertEqual(flushed.first?.queryLen, 11)
        XCTAssertEqual(torn.flush(), [])
        XCTAssertEqual(torn.tick(at: 999), [])
        XCTAssertEqual(torn.answerAudio(callIds: ["call_3"], at: 302), [])
    }

    /// A model call whose search never began (the phone answered it, the board refused it, it joined a running search of
    /// the same query, or it was cut off and never re-run) is no lookup turn: nothing is written for it at the timeout,
    /// at teardown or when too many turns are open, and its wearer item stays free for a later lookup. The router's
    /// quick_start (`searchStarted`) makes a turn a lookup; one sibling's is enough.
    func testACallThatStartsNoSearchIsNoLookupTurn() throws {
        var meter = FastTurnMeter(rules: try rules())
        meter.speechStopped(itemId: "item_1", at: 100, localEndOfSpeech: 99.4)
        meter.modelCall(callId: "call_1", itemId: "item_1", at: 101, query: "when to leave for the 10:00", preamble: true)
        meter.searchStarted(callId: "call_unknown")   // another call's start changes nothing here
        XCTAssertEqual(meter.tick(at: 131), [], "no search began: nothing at the timeout")
        // Its wearer item was not written: a later call for the item whose search begins is still a lookup turn.
        meter.modelCall(callId: "call_1b", itemId: "item_1", at: 132, query: "arsenal score", preamble: false)
        meter.searchStarted(callId: "call_1b")
        XCTAssertEqual(meter.answerAudio(callIds: ["call_1b"], at: 135).map(\.queryLen), [13])

        var torn = FastTurnMeter(rules: nil)
        torn.speechStopped(itemId: "item_2", at: 200, localEndOfSpeech: nil)
        torn.modelCall(callId: "call_2", itemId: "item_2", at: 201, query: "when to leave for the 10:00", preamble: false)
        torn.speechStopped(itemId: "item_3", at: 202, localEndOfSpeech: nil)
        torn.modelCall(callId: "call_3", itemId: "item_3", at: 203, query: "tube strike", preamble: false)
        torn.searchStarted(callId: "call_3")
        XCTAssertEqual(torn.flush().map(\.queryLen), [11], "teardown writes only the turn whose search began")

        // Siblings (two calls for one question): one search is enough for the turn.
        var siblings = FastTurnMeter(rules: nil)
        siblings.speechStopped(itemId: "item_4", at: 300, localEndOfSpeech: nil)
        siblings.modelCall(callId: "call_4a", itemId: "item_4", at: 301, query: "when to leave for the 10:00", preamble: false)
        siblings.modelCall(callId: "call_4b", itemId: "item_4", at: 301, query: "pret latte price", preamble: false)
        siblings.searchStarted(callId: "call_4b")
        XCTAssertEqual(siblings.tick(at: 331).count, 1)

        // Too many open: the oldest goes early, with null answer timings, only when its search began.
        func fiveTurns(searchingTheOldest: Bool) -> FastTurnMeter {
            var five = FastTurnMeter(rules: nil)
            for i in 0..<5 {
                five.speechStopped(itemId: "item_\(i)", at: 400 + Double(i), localEndOfSpeech: nil)
                five.modelCall(callId: "call_\(i)", itemId: "item_\(i)", at: 400.5 + Double(i), query: "pret latte price",
                               preamble: false)
                if i > 0 || searchingTheOldest { five.searchStarted(callId: "call_\(i)") }
            }
            return five
        }
        var unsearched = fiveTurns(searchingTheOldest: false)
        XCTAssertEqual(unsearched.tick(at: 405), [], "the fifth turn pushed out the oldest, whose search never began")
        var searched = fiveTurns(searchingTheOldest: true)
        let early = searched.tick(at: 405)
        XCTAssertEqual(early.count, 1, "the oldest lookup, pushed out by the fifth, goes early")
        XCTAssertNil(early.first?.sToAnswerMs)
    }

    // MARK: Timings

    func testTranscriptAndFirstDeltaLead() throws {
        var meter = FastTurnMeter(rules: try rules())
        meter.speechStopped(itemId: "item_1", at: 100, localEndOfSpeech: 99.41)
        meter.transcriptDelta(itemId: "item_1", at: 100.12)
        meter.transcriptDelta(itemId: "item_1", at: 100.3)   // only the first delta counts
        meter.transcriptCompleted(itemId: "item_1", at: 100.45)
        meter.specFired(itemId: "item_1", at: 100.46)         // fired from the server transcript: after S
        meter.specReturned(itemId: "item_1", ms: 3770, serverMs: 3330, provider: .gemini)
        let query = "who won the arsenal game last night"
        meter.modelCall(callId: "call_1", itemId: "item_1", at: 101.27, query: query, preamble: false)
        meter.adopted(callId: "call_1", state: .inflight)
        meter.cardShown(callId: "call_1", at: 104.6)
        let record = try XCTUnwrap(meter.answerAudio(callIds: ["call_1"], at: 105.5).first)
        XCTAssertEqual(record.transcriptMs, 450, "completed - S")
        XCTAssertEqual(record.firstDeltaLeadMs, 330, "completed - first delta")
        XCTAssertEqual(record.queryLen, query.count, "the model's query")
        XCTAssertEqual(record.queryLen, 35)
        XCTAssertEqual(record.freshness, .newsLive, "the model's query")
        XCTAssertEqual(record.sToCardMs, 4600)
        XCTAssertEqual(record.sToAnswerMs, 5500)
        XCTAssertEqual(record.eosToAnswerMs, 6090)
        XCTAssertEqual(record.fireBeforeSMs, -460, "fired 0.46 s after S")
        XCTAssertEqual(record.specMs, 3770)
        XCTAssertEqual(record.serverMs, 3330, "an adopted spec's result is the answer's")
        XCTAssertEqual(record.provider, .gemini)
        XCTAssertEqual(record.path, .inflight)

        // Each item keeps its own clock: a later item's speech never moves this turn's S, and only the turn's
        // own transcript counts. A local fire before S (FA-2) counts as a positive lead.
        var two = FastTurnMeter(rules: try rules())
        two.speechStopped(itemId: "item_a", at: 10, localEndOfSpeech: nil)
        two.specFired(itemId: "item_a", at: 9.25)
        two.specReturned(itemId: "item_a", ms: 4000, serverMs: 3500, provider: .gemini)
        two.modelCall(callId: "call_a", itemId: "item_a", at: 11.2, query: "is pret open now", preamble: true)
        two.speechStopped(itemId: "item_b", at: 12, localEndOfSpeech: nil)
        two.transcriptCompleted(itemId: "item_b", at: 12.5)
        two.transcriptCompleted(itemId: "item_a", at: 12.8)
        let a = try XCTUnwrap(two.answerAudio(callIds: ["call_a"], at: 15).first)
        XCTAssertEqual(a.sToAnswerMs, 5000)
        XCTAssertEqual(a.transcriptMs, 2800)
        XCTAssertEqual(a.fireBeforeSMs, 750)
        XCTAssertEqual(a.freshness, .dayRelative)
        XCTAssertEqual(a.queryLen, 16)
        XCTAssertEqual(a.path, .miss, "a spec ran for the item and nothing adopted it")
        XCTAssertEqual(a.specMs, 4000)
        XCTAssertNil(a.serverMs, "a missed spec's result is not the answer's")
        XCTAssertNil(a.provider)

        // Without the rules file the length is still measured; the class is null.
        var bare = FastTurnMeter(rules: nil)
        bare.speechStopped(itemId: "item_c", at: 20, localEndOfSpeech: nil)
        bare.modelCall(callId: "call_c", itemId: "item_c", at: 21, query: "flat white price", preamble: false)
        let c = try XCTUnwrap(bare.answerAudio(callIds: ["call_c"], at: 24).first)
        XCTAssertEqual(c.queryLen, 16)
        XCTAssertNil(c.freshness)
    }

    // MARK: Typed events (A13)

    func testEveryFastEventIsTyped() throws {
        // The builder takes Int, Double, Bool, enum codes and validated ids. (The field names below only carry the
        // values: this pins the builder's types, not the fast_turn schema.)
        enum Sample: String, CaseIterable { case code = "news_live", text = "How much is it at Pret" }
        let probe = FastProbe(.turn)
            .with(.queryLen, 33)
            .with(.specMs, 3770.4)
            .with(.serverMs, Double.nan)
            .with(.transcriptMs, Double.infinity)
            .with(.preamble, true)
            .with(.path, FastPath.ready)
            .with(.freshness, Sample.text)
            .with(.provider, ProbeId("call_AB-12"))
            .with(.firstDeltaLeadMs, Int?.none)
        XCTAssertEqual(probe.name, "fast_turn")
        XCTAssertEqual(probe.data["query_len"], .int(33))
        XCTAssertEqual(probe.data["spec_ms"], .double(3770.4))
        XCTAssertEqual(probe.data["server_ms"], JSONValue.null, "a non-finite number is null, never a broken line")
        XCTAssertEqual(probe.data["transcript_ms"], JSONValue.null)
        XCTAssertEqual(probe.data["preamble"], .bool(true))
        XCTAssertEqual(probe.data["path"], .string("ready"))
        XCTAssertEqual(probe.data["freshness"], JSONValue.null, "a raw value that is not a code is dropped")
        XCTAssertEqual(FastProbe(.turn).with(.freshness, Sample.code).data["freshness"], .string("news_live"))
        XCTAssertEqual(probe.data["provider"], .string("call_AB-12"))
        XCTAssertEqual(probe.data["first_delta_lead_ms"], JSONValue.null)
        XCTAssertEqual(probe.data.count, 9)

        // ProbeId: ^[A-Za-z0-9_-]{1,64}$; anything else is dropped.
        XCTAssertEqual(ProbeId("call_DmJ3xY-9")?.rawValue, "call_DmJ3xY-9")
        XCTAssertEqual(ProbeId(String(repeating: "a", count: 64))?.rawValue.count, 64)
        for bad in ["", " ", "call 1", "call_1\n", "how much is a flat white", "café", "a@example.com", "../x",
                    "call.1", "call/1", "Ｃall", String(repeating: "a", count: 65)] {
            XCTAssertNil(ProbeId(bad), bad)
        }
        XCTAssertNil(ProbeId(nil))
        XCTAssertEqual(FastProbe(.turn).with(.provider, ProbeId("call 1")).data["provider"], JSONValue.null)

        // Every fast_turn the meter writes: the 13 plan fields, as numbers, bools, nulls and codes only.
        var meter = FastTurnMeter(rules: try rules())
        meter.speechStopped(itemId: "item_1", at: 100, localEndOfSpeech: 99.4)
        meter.transcriptDelta(itemId: "item_1", at: 100.2)
        meter.transcriptCompleted(itemId: "item_1", at: 100.45)
        meter.specFired(itemId: "item_1", at: 100.46)
        meter.specReturned(itemId: "item_1", ms: 3770, serverMs: 3330, provider: .openai)
        let query = "what time does boots close today, a@example.com 07700 900123"
        meter.modelCall(callId: "call_1", itemId: "item_1", at: 101.27, query: query, preamble: true)
        meter.adopted(callId: "call_1", state: .ready)
        meter.cardShown(callId: "call_1", at: 101.3)
        let record = try XCTUnwrap(meter.answerAudio(callIds: ["call_1"], at: 102.2).first)
        let logged = record.probe
        XCTAssertEqual(logged.name, "fast_turn")
        XCTAssertEqual(Set(logged.data.keys), Self.turnKeys)
        for (key, value) in logged.data {
            switch value {
            case .int, .double, .bool, .null: break
            case .string(let code):
                XCTAssertTrue(Self.isCode(code), "\(key): \(code)")
                XCTAssertTrue(["path", "provider", "freshness"].contains(key), "\(key) carries a code")
            case .array, .object: XCTFail("\(key) is not a scalar")
            }
        }
        XCTAssertEqual(logged.data["path"], .string("ready"))
        XCTAssertEqual(logged.data["provider"], .string("openai"))
        XCTAssertEqual(logged.data["freshness"], .string("day_relative"))
        XCTAssertEqual(logged.data["preamble"], .bool(true))
        XCTAssertEqual(logged.data["query_len"], .int(query.count))
        XCTAssertFalse(logged.data.values.contains { $0.encodedString().contains("example") }, "no text from the query")

        // The record itself holds no text: numbers, bools and enum codes only.
        for child in Mirror(reflecting: record).children {
            let type = String(describing: Swift.type(of: child.value))
            XCTAssertFalse(type.contains("String") || type.contains("Substring") || type.contains("Character"),
                           "\(child.label ?? "?"): \(type)")
        }

        // No raw String parameter (A13): nothing in FastProbe's declaration takes text, so free text cannot compile in.
        let source = try String(contentsOf: Self.iosRoot.appendingPathComponent(
            "AsterPocket/Conversation/Logic/FastAnswerMetrics.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "\nstruct FastProbe"), "FastProbe is declared")
        let end = try XCTUnwrap(source.range(of: "\n}\n", range: start.upperBound..<source.endIndex))
        let block = String(source[start.lowerBound..<end.upperBound])
        let declaration = try NSRegularExpression(pattern: #"\b(?:func|init|subscript)\b[^(\n]*\(([^)]*)\)"#)
        let textTypes = ["String", "Substring", "Character", "StaticString", "NSString", "JSONValue", "Any",
                         "AnyObject", "AnyHashable", "CustomStringConvertible"].joined(separator: "|")
        let textType = try NSRegularExpression(
            pattern: #":\s*(?:inout\s+)?(?:\[\s*)?(?:Swift\.)?(?:"# + textTypes + #")\b"#)
        let matches = declaration.matches(in: block, range: NSRange(block.startIndex..., in: block))
        XCTAssertGreaterThanOrEqual(matches.count, 6, "the builder's declarations were found")
        for match in matches {
            let params = (block as NSString).substring(with: match.range(at: 1))
            XCTAssertEqual(textType.numberOfMatches(in: params, range: NSRange(params.startIndex..., in: params)), 0,
                           "a text parameter: (\(params))")
        }
        XCTAssertTrue(block.contains("private(set) var data"), "the fields are written only through the builder")
    }

    /// FA1-5: fast_fallback (an adopted search still running came back unusable, so the model's own query ran once) goes
    /// through the same builder: the call's id, the spec's book id and `why`, `unsure` or an error code the server or the
    /// app chose. That code is a `ProbeCode`: pipeline_report's CODE pattern, or dropped (null), never text.
    func testFallbackEventCarriesCodesOnly() {
        let probe = FastProbe(.fallback)
            .with(.callId, ProbeId("call_DmJ3xY-9"))
            .with(.spec, 7)
            .with(.why, ProbeCode("quick_too_soon"))
        XCTAssertEqual(probe.name, "fast_fallback")
        XCTAssertEqual(probe.data, ["call_id": .string("call_DmJ3xY-9"), "spec": .int(7), "why": .string("quick_too_soon")])

        for code in ["unsure", "transport", "cancelled", "quick_spec_rate_limited", "upstream_error", "http_503", "a.b:c-d",
                     "0", String(repeating: "a", count: 40)] {
            XCTAssertEqual(ProbeCode(code)?.rawValue, code, code)
        }
        for bad in ["", " ", "Transport", "The search failed", "how much is a flat white", "café", "_unsure", "-x",
                    "a@example.com", "quick too soon", "unsure\n", String(repeating: "a", count: 41)] {
            XCTAssertNil(ProbeCode(bad), bad)
        }
        XCTAssertNil(ProbeCode(nil))
        XCTAssertEqual(FastProbe(.fallback).with(.why, ProbeCode("The search failed")).data["why"], JSONValue.null,
                       "text is dropped, never logged")
    }

    /// FA1-6: every speculative event has one typed constructor, and each writes exactly its fields: codes, ids, counts,
    /// flags and ms. Never a word of his line (the book keeps it for the match), the spec's query or the model's.
    func testSpecEventsCarryCodesOnly() throws {
        let words = "Aster, how much is a flat white at the bench cafe? a@example.com"
        let entry = SpecEntry(id: 3, itemId: "item_AB-1", query: "how much is a flat white at the bench cafe", key: "k",
                              source: .serverFinal, confidence: .high, cues: [.price, .hours], compound: true,
                              utterance: words, place: nil, firedAt: 10)
        XCTAssertEqual(FastProbe.fire(entry).name, "fast_fire")
        XCTAssertEqual(FastProbe.fire(entry).data, [
            "spec": 3, "item": "item_AB-1", "source": "server_final", "conf": "high",
            "cues": .array([.string("price"), .string("hours")]), "compound": true, "query_len": 42,
        ])

        XCTAssertEqual(FastProbe.skip(.book(.strictNoName), item: ProbeId("item_1")).data,
                       ["item": "item_1", "reason": "strict_no_name"])
        XCTAssertEqual(FastProbe.skip(.detector(.privateData), item: ProbeId("item_1")).data["reason"], .string("private"))
        XCTAssertEqual(FastProbe.skip(.pacer(.budgetHour), item: ProbeId("item_1")).data["reason"],
                       .string("budget_hour"))
        XCTAssertEqual(FastProbe.skip(.book(.claimed), item: ProbeId(words)).data,
                       ["item": .null, "reason": "claimed"], "an id that is not an id is dropped")

        var answer = QuickSearchResult(answer: "A flat white is £3.95 at the bench café.", facts: ["Flat white · £3.95"],
                                       unsure: false, sources: [], live: true, searched: true, model: "stub",
                                       serviceTier: nil, elapsedMs: 3100)
        answer.provider = "gemini"
        answer.fact = QuickFact(value: "£3.95", label: "Flat white")
        XCTAssertEqual(FastProbe.result(spec: 3, result: answer, error: nil, ms: 3770, admission: false).data, [
            "spec": 3, "ok": true, "ms": 3770, "server_ms": 3100, "provider": "gemini", "unsure": false, "fact": true,
            "error": .null, "admission": false,
        ])
        XCTAssertEqual(FastProbe.result(spec: 4, result: nil, error: ProbeCode("quick_too_soon"), ms: 220,
                                        admission: true).data, [
            "spec": 4, "ok": false, "ms": 220, "server_ms": .null, "provider": .null, "unsure": .null, "fact": .null,
            "error": "quick_too_soon", "admission": true,
        ])
        answer.provider = "perplexity"
        XCTAssertEqual(FastProbe.result(spec: 5, result: answer, error: nil, ms: 1, admission: false).data["provider"],
                       JSONValue.null, "an arm the phone does not know is null")

        XCTAssertEqual(FastProbe.adopt(callId: ProbeId("call_1"), spec: 3, state: .ready, reverse: 100, leadMs: 820,
                                       ageMs: 120, sameItem: true).data, [
            "call_id": "call_1", "spec": 3, "state": "ready", "reverse": 100, "lead_ms": 820, "age_ms": 120,
            "same_item": true,
        ])
        XCTAssertEqual(FastProbe.adopt(callId: ProbeId("call_2"), spec: 4, state: .inflight, reverse: 75, leadMs: 400,
                                       ageMs: nil, sameItem: nil).data["age_ms"], JSONValue.null)
        XCTAssertEqual(FastProbe.miss(callId: ProbeId("call_3"), reason: .noSpec, reverse: nil, liveSpecs: 0).data,
                       ["call_id": "call_3", "reason": "none", "reverse": .null, "live_specs": 0])
        XCTAssertEqual(FastProbe.cancel(spec: 3, reason: .cancelCommand).data, ["spec": 3, "reason": "cancel_cmd"])
        XCTAssertEqual(FastProbe.image(spec: 3, prefetched: true, used: false).data,
                       ["spec": 3, "prefetched": true, "used": false])
        XCTAssertEqual(Set(FastProbe.Event.allCases.map(\.rawValue)),
                       ["fast_turn", "fast_ack_skipped", "fast_fallback", "fast_fire", "fast_skip", "fast_result",
                        "fast_adopt", "fast_miss", "fast_cancel", "fast_image"])

        // A list of codes drops a raw value that is not one; ms are whole, either sign, and never infinite.
        enum Sample: String, CaseIterable { case code = "price", text = "How much" }
        XCTAssertEqual(FastProbe(.fire).with(.cues, [Sample.code, .text, .code]).data["cues"],
                       .array([.string("price"), .string("price")]))
        XCTAssertEqual(FastProbe.ms(0.8204), 820)
        XCTAssertEqual(FastProbe.ms(-0.45), -450)
        XCTAssertNil(FastProbe.ms(.nan))
        XCTAssertNil(FastProbe.ms(1e9))

        let all: [FastProbe] = [.fire(entry), .skip(.book(.claimed), item: ProbeId("item_1")),
                   .result(spec: 3, result: answer, error: nil, ms: 3770, admission: false),
                   .adopt(callId: ProbeId("call_1"), spec: 3, state: .ready, reverse: 100, leadMs: 1, ageMs: 1, sameItem: true),
                   .miss(callId: ProbeId("call_3"), reason: .unexplained, reverse: 40, liveSpecs: 1),
                   .cancel(spec: 3, reason: .ttl), .image(spec: 3, prefetched: false, used: true)]
        let encoded = String(decoding: try JSONEncoder().encode(all.map { JSONValue.object($0.data) }), as: UTF8.self)
            .lowercased()
        for text in ["flat white", "bench", "cafe", "aster", "example", "3.95"] {
            XCTAssertFalse(encoded.contains(text), "a fast_* event carries \"\(text)\"")
        }
    }
}
