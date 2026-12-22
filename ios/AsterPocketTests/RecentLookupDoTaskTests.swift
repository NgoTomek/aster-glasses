// Wave 2 cloud bridge (docs/wave2/cloud-bridge-design.md §5.6, §5.10; critique B10, B13; build plan step P5): the
// machine's hooks on the history and quick paths. A do_task ask is logged and archived like a lookup (the model's own
// `request`, labelled "Asked the machine"); a do_task cut off by his own speech is never re-run; a job's result is named
// machine_result when it is owed again; and only with hands and "Check live prices on the machine" on does an unsure quick
// result's note carry B10's one escalation rule. Pure; synthetic values. Nothing here has run on the phone.

import XCTest

private let london = TimeZone(identifier: "Europe/London")!
/// Fri 20 Nov 2026 18:00 in London (UTC+0).
private let six = Date(timeIntervalSince1970: 1_795_197_600)
private func at(_ minutes: Double) -> Date { six.addingTimeInterval(minutes * 60) }
private func args(_ object: [String: JSONValue]) -> String { JSONValue.object(object).encodedString() }

final class RecentLookupDoTaskTests: XCTestCase {
    private let request = "find the cheapest direct flight from London to Warsaw on 2 November"

    private func input(_ current: [RecentEntry]) -> RecentContextInput {
        RecentContextInput(kind: .renewal, now: at(30), timeZone: london, flagOn: true, offRecord: false,
                           privateToLens: true, current: current, currentStartedAt: six,
                           earlier: RecentContextPolicy.earlierPart([], now: at(30), timeZone: london, excluding: nil,
                                                                    privateToLens: true, forgottenShapes: []),
                           earlierAccess: .ok, forgottenShapes: [], owedCallIds: [])
    }

    private func quick(_ answer: String, unsure: Bool) -> QuickSearchResult {
        QuickSearchResult(answer: answer, facts: [], unsure: unsure, sources: [], live: true, searched: true, model: "stub",
                          serviceTier: nil, elapsedMs: 900)
    }

    func testAskComesFromRequestAndLabelIsAskedTheMachine() {
        let call = args(["request": .string(request), "label": "Flights WAW", "understood": "LON → WAW · Mon 2 Nov",
                         "kind": "prices"])
        XCTAssertTrue(RecentLookup.tools.contains("do_task"))
        XCTAssertEqual(RecentLookup.ask(tool: "do_task", arguments: call), request)
        XCTAssertEqual(RecentLookup.askLabel("do_task"), "Asked the machine")
        XCTAssertNil(RecentLookup.ask(tool: "do_task", arguments: args(["query": .string(request)])),
                     "do_task's words are its request, never a query key")
        XCTAssertNil(RecentLookup.ask(tool: "do_task", arguments: args(["request": "   "])))
        XCTAssertNil(RecentLookup.ask(tool: "task_reply", arguments: args(["task": 1, "text": "not Luton"])),
                     "an answer to a job is not an ask")
        XCTAssertNil(RecentLookup.ask(tool: "stop_everything", arguments: "{}"))
        let long = String(repeating: "compare the gyms near Leeds station ", count: 20)
        XCTAssertLessThanOrEqual(RecentLookup.ask(tool: "do_task", arguments: args(["request": .string(long)]))?.count ?? 0,
                                 RecentLookup.askCharacters + 1, "clipped like every ask")
        XCTAssertEqual(RecentLookup.askLabel("quick_search"), "Looked up", "the other labels are unchanged")
        XCTAssertEqual(RecentLookup.askLabel("research"), "Looked into")
        XCTAssertEqual(RecentLookup.askLabel(nil), "Looked up")
        // In RECENT CONVERSATION the ask shows once its job is on the board, and the result under it.
        var log = RecentTurnLog()
        log.turnBegan(itemId: "i1")
        log.responseCreated(id: "r1")
        log.wearer("Find me the cheapest flight to Warsaw on the 2nd", itemId: "i1", at: at(1))
        log.ask(callId: "job1", tool: "do_task", arguments: call, responseId: "r1", at: at(1))
        XCTAssertEqual(RecentContextPolicy.renderableCount(log.entries), 1, "not shown until the job starts")
        var job = TaskItem(id: "job1", number: 1, kind: .job, title: "Flights WAW", query: request, startedAt: 60)
        XCTAssertEqual(log.tasksChanged([job], stored: { _ in nil }, at: at(1)).started.map(\.tool), ["do_task"])
        let result = HandsResult(hero: "£84", label: "Ryanair · Mon 2 Nov 07:10 STN",
                                 rows: [HandsResultRow(label: "easyJet 09:40 LGW", value: "£91")],
                                 summary: "Cheapest direct is Ryanair from Stansted.", sources: [], checkedAt: at(2),
                                 confidence: .checked, isPrivate: false, stoppedAt: nil)
        guard let bridged = HandsResultBridge.quickResult(result) else { return XCTFail("no bridged result") }
        job.state = .done
        job.finishedAt = 120
        job.resultRef = TaskResultRef(key: "job1")
        _ = log.tasksChanged([job], stored: { $0 == "job1" ? .answer(query: self.request, result: bridged) : nil }, at: at(2))
        let text = RecentContextPolicy.build(input(log.entries)).text ?? ""
        XCTAssertTrue(text.contains("18:01 Asked the machine: \(request)"), text)
        XCTAssertTrue(text.contains("18:02 Found: \"£84 \u{00B7} Ryanair"), text)
    }

    func testDoTaskIsNeverRerun() {
        XCTAssertFalse(DroppedToolRerun.rerunnable.contains("do_task"), "B13: a cut job is not re-run; the model calls again")
        XCTAssertEqual(DroppedToolRerun.rerunnable, ["quick_search", "research", "search_web"])
        let call = args(["request": .string(request), "query": .string(request), "label": "Flights WAW", "kind": "prices"])
        for name in ["do_task", "task_reply", "stop_everything"] {
            XCTAssertFalse(DroppedToolRerun.shouldRerun(name: name, arguments: call, status: "cancelled",
                                                        reason: "turn_detected"), name)
        }
        XCTAssertTrue(DroppedToolRerun.shouldRerun(name: "quick_search", arguments: args(["query": "weather Leeds"]),
                                                   status: "cancelled", reason: "turn_detected"), "lookups still re-run")
    }

    func testMachineEscalationLineOnlyWhenAsked() {
        let unsure = quick("Couldn't confirm a live fare right now.", unsure: true)
        let sure = quick("Off-peak return £28.60.", unsure: false)
        let query = "flights to Warsaw on the 2nd"
        let todayLine = "The result is UNSURE: say so in one sentence and offer to research it."
        let today = QuickMessage.result(callId: "c1", query: query, result: unsure, cardText: nil, movedOn: false)
        XCTAssertTrue(today.contains(todayLine + "\n"))
        XCTAssertFalse(today.contains("do_task"))
        XCTAssertEqual(QuickMessage.result(callId: "c1", query: query, result: unsure, cardText: nil, movedOn: false,
                                           machineEscalation: false), today, "the default is byte-identical to today")
        let escalating = QuickMessage.result(callId: "c1", query: query, result: unsure, cardText: nil, movedOn: false,
                                             machineEscalation: true)
        for words in ["UNSURE", "live price, availability or opening hours", "no figure", "\"Checking it live.\"",
                      "call do_task"] {
            XCTAssertTrue(escalating.contains(words), words)
        }
        XCTAssertEqual(escalating.replacingOccurrences(of: QuickMessage.machineUnsureLine, with: todayLine), today,
                       "only the unsure line changes")
        let longer = QuickMessage.result(callId: "c2", query: query, result: unsure, cardText: "£84 · Ryanair",
                                         movedOn: true, noCardHint: true, label: "longer_look_result", number: 2)
        XCTAssertEqual(QuickMessage.result(callId: "c2", query: query, result: unsure, cardText: "£84 · Ryanair",
                                           movedOn: true, noCardHint: true, label: "longer_look_result", number: 2,
                                           machineEscalation: true)
                        .replacingOccurrences(of: QuickMessage.machineUnsureLine, with: todayLine), longer)
        XCTAssertEqual(QuickMessage.result(callId: "c3", query: query, result: sure, cardText: nil, movedOn: false,
                                           machineEscalation: true),
                       QuickMessage.result(callId: "c3", query: query, result: sure, cardText: nil, movedOn: false),
                       "a sure result never escalates")
        // One combined delivery: only its unsure item carries the rule.
        let items = [QuickMessage.CombinedItem(callId: "c1", query: query, result: unsure, label: "quick_result", number: 1,
                                               redelivery: false),
                     QuickMessage.CombinedItem(callId: "c2", query: "weather Leeds", result: sure, label: "quick_result",
                                               number: 2, redelivery: true)]
        let combinedToday = QuickMessage.combined(items, cardText: nil)
        XCTAssertTrue(combinedToday.contains("This one is UNSURE: say so.\n"))
        XCTAssertEqual(QuickMessage.combined(items, cardText: nil, machineEscalation: false), combinedToday)
        let combined = QuickMessage.combined(items, cardText: nil, machineEscalation: true)
        XCTAssertEqual(combined.components(separatedBy: "call do_task").count, 2, "one escalation line, for the unsure item")
        XCTAssertTrue(combined.contains("live price, availability or opening hours"))
        XCTAssertEqual(combined.replacingOccurrences(of: QuickMessage.combinedMachineUnsureLine,
                                                     with: "This one is UNSURE: say so."), combinedToday)
    }

    func testDeliveryKindsNameTheirResults() {
        XCTAssertEqual(ResultDelivery.Kind.quick.wireLabel, "quick_result")
        XCTAssertEqual(ResultDelivery.Kind.research.wireLabel, "search_result")
        XCTAssertEqual(ResultDelivery.Kind.job.wireLabel, "machine_result")
        let quickDelivery = ResultDelivery(kind: .quick, callId: "c1", query: "weather Leeds")
        let research = ResultDelivery(kind: .research, callId: "c2", query: "trains to Leeds")
        let job = ResultDelivery(kind: .job, callId: "job1", query: request)
        XCTAssertEqual(QuickMessage.unheard([quickDelivery, research]), QuickMessage.frame
                        + "The wearer spoke over quick_result c1 (\"weather Leeds\") and search_result c2 (\"trains to "
                        + "Leeds\") before it was heard. Answer what they just said first. Then, only if it still fits, "
                        + "give that result in one short sentence; never repeat it if they moved on.", "today's words")
        XCTAssertEqual(QuickMessage.redeliver([quickDelivery]), QuickMessage.frame
                        + "The reply for quick_result c1 (\"weather Leeds\") was cut off before it was heard. If you have "
                        + "not given it since, give it now in one short sentence; if you already did, say nothing.")
        XCTAssertTrue(QuickMessage.unheard([job]).contains("spoke over machine_result job1 (\"find the cheapest"))
        XCTAssertTrue(QuickMessage.redeliver([job]).contains("The reply for machine_result job1 (\"find the cheapest"))
    }
}
