// Responsive round, bg-search (27 Oct):
// quick searches through the REAL ConversationController, ToolRouter and LensController (R2BHarness), with a quick route
// the test holds and releases by query, so each result lands exactly when the test says. Synthetic queries, answers and
// timings only; no words from any log. Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

/// A quick route that holds every request until the test releases it (by a word of its query), answers each with its
/// own canned body, and counts how many it held at once. No network.
final class HeldQuickRoute: URLProtocol, @unchecked Sendable {
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [HeldQuickRoute] = []
        private var queries: [String] = []
        private var groupKeys: [String?] = []
        private var most = 0
        private var quickTimeouts: Set<String> = []

        func reset() { lock.withLock { held = []; queries = []; groupKeys = []; most = 0; quickTimeouts = [] } }

        /// The responsive landing's fix-up: a held quick-route request whose query contains `word` answers, when released,
        /// as the server's own quick deadline does (504 search_timeout), so the router makes it a longer look at once. Any
        /// other route (the longer look's) answers as before.
        func timeOutOnTheQuickRoute(_ word: String) { lock.withLock { _ = quickTimeouts.insert(word) } }

        fileprivate func timesOut(query: String, path: String) -> Bool {
            lock.withLock { path == QuickSearchRequest.route && quickTimeouts.contains { query.contains($0) } }
        }

        /// Every query that reached the route, in order.
        var seenQueries: [String] { lock.withLock { queries } }
        /// The `group_key` each request carried (nil: none), in order.
        var seenGroupKeys: [String?] { lock.withLock { groupKeys } }
        var heldCount: Int { lock.withLock { held.count } }
        /// The most requests held at the same time.
        var mostHeldAtOnce: Int { lock.withLock { most } }

        fileprivate func arrived(_ stub: HeldQuickRoute, query: String, groupKey: String?) {
            lock.withLock {
                held.append(stub)
                queries.append(query)
                groupKeys.append(groupKey)
                most = max(most, held.count)
            }
        }

        fileprivate func left(_ stub: HeldQuickRoute) { lock.withLock { held.removeAll { $0 === stub } } }

        /// Answers the held requests whose query contains `word`, each with its own body.
        func release(_ word: String) {
            let out = lock.withLock { () -> [HeldQuickRoute] in
                let hit = held.filter { $0.query.contains(word) }
                held.removeAll { $0.query.contains(word) }
                return hit
            }
            out.forEach { $0.answerLater() }
        }
    }

    static let script = Script()

    static let pret = Data("""
    {"answer":"A Pret flat white is £3.95.","facts":["Flat white · £3.95"],
     "sources":[{"id":"s1","url":"https://www.pret.co.uk/en-GB/products","title":"Pret menu"}],
     "searched":true,"fact":{"value":"£3.95","label":"Pret flat white"},
     "visual":{"type":"fact","value":"£3.95","label":"Pret flat white","source":"Pret menu"},
     "model":"stub","elapsedMs":900}
    """.utf8)
    static let costa = Data("""
    {"answer":"A Costa flat white is £3.40.","facts":["Flat white · £3.40"],
     "sources":[{"id":"s1","url":"https://www.costa.co.uk/menu","title":"Costa menu"}],
     "searched":true,"fact":{"value":"£3.40","label":"Costa flat white"},
     "visual":{"type":"fact","value":"£3.40","label":"Costa flat white","source":"Costa menu"},
     "model":"stub","elapsedMs":900}
    """.utf8)

    private var clientLoop: CFRunLoop?
    /// Written before `arrived` (under the script's lock), read only under it afterwards.
    private var query = ""

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        clientLoop = CFRunLoopGetCurrent()
        let body = FastRouteStub.bodyData(of: request).flatMap { JSONValue.decode($0) }
        query = body?["query"]?.stringValue ?? ""
        Self.script.arrived(self, query: query, groupKey: body?["group_key"]?.stringValue)
    }

    override func stopLoading() { Self.script.left(self) }

    /// Answered on its loading thread's run loop, as URLProtocol expects.
    fileprivate func answerLater() {
        guard let loop = clientLoop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { self.answer() }
        CFRunLoopWakeUp(loop)
    }

    private func answer() {
        guard let url = request.url else { return }
        let timeout = Self.script.timesOut(query: query, path: url.path)
        guard let response = HTTPURLResponse(url: url, statusCode: timeout ? 504 : 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: timeout ? Self.quickTimeout : query.contains("Costa") ? Self.costa : Self.pret)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// The server's own quick deadline: the router promotes such a check to a longer look.
    static let quickTimeout = Data(#"{"error":{"code":"search_timeout","message":"The quick check took too long."}}"#.utf8)
}

@MainActor
final class QuickSearchBackgroundHostTests: XCTestCase {
    private var route: HeldQuickRoute.Script { HeldQuickRoute.script }

    private func harness() async -> R2BHarness {
        HeldQuickRoute.script.reset()
        let h = R2BHarness(quickStub: HeldQuickRoute.self)
        await h.start()
        return h
    }

    // MARK: Turns, replies and the floor

    /// One wearer turn as server VAD sends it: his speech, the response it started, his words.
    private func turn(_ h: R2BHarness, _ item: String, _ words: String, response: String) {
        h.server(.speechStarted(itemId: item, audioStartMs: nil))
        h.server(.speechStopped(itemId: item, audioEndMs: nil))
        h.server(.responseCreated(responseId: response))
        h.server(.inputTranscriptCompleted(itemId: item, transcript: words))
    }

    /// The model's reply: its words (audio), then its calls.
    private func reply(_ h: R2BHarness, _ response: String, said: String?, calls: [RealtimeFunctionCall] = []) {
        if let said { h.server(.outputTranscriptDelta(responseId: response, delta: said)) }
        h.server(.responseDone(responseId: response, status: "completed", functionCalls: calls))
    }

    private func search(_ id: String, _ query: String, label: String, in response: String) -> RealtimeFunctionCall {
        RealtimeFunctionCall(callId: id, name: "quick_search", arguments: #"{"query":"\#(query)","label":"\#(label)"}"#,
                             itemId: nil, responseId: response)
    }

    /// His 0.6 s speech grace has passed (the floor reads the controller's clock, real time).
    private func graceOver(_ h: R2BHarness) {
        h.conversation.turnSpeechEndedAt = h.conversation.now - ResultFloor.speechGrace - 0.1
    }

    /// He asks for the Pret price; the model says "Checking." and calls quick_search, which the route holds.
    private func askPret(_ h: R2BHarness, call: String = "call_pret") async {
        turn(h, "item_ask", "Aster, how much is a flat white at Pret?", response: "resp_ask")
        reply(h, "resp_ask", said: "Checking.", calls: [search(call, "Pret flat white price", label: "Pret prices",
                                                                in: "resp_ask")])
        await h.wait { self.route.heldCount == 1 }
        XCTAssertEqual(route.heldCount, 1, "the search is out, held at the route")
    }

    /// He asks for both prices; the model calls one quick_search per option in the same response, both held.
    private func askBoth(_ h: R2BHarness) async {
        turn(h, "item_cmp", "Aster, is a flat white cheaper at Pret or at Costa?", response: "resp_cmp")
        reply(h, "resp_cmp", said: "Checking both.",
              calls: [search("call_p", "Pret flat white price", label: "Pret", in: "resp_cmp"),
                      search("call_c", "Costa flat white price", label: "Costa", in: "resp_cmp")])
        await h.wait { self.route.heldCount == 2 }
        XCTAssertEqual(route.heldCount, 2, "both searches are out at once")
    }

    /// The result for `word` lands (the route answers; the router logs quick_result).
    private func land(_ h: R2BHarness, _ word: String, call: String) async {
        let before = h.records("quick_result").filter { $0.data["call_id"] == .string(call) }.count
        route.release(word)
        await h.wait { h.records("quick_result").filter { $0.data["call_id"] == .string(call) }.count > before }
        XCTAssertFalse(h.records("quick_result").filter { $0.data["call_id"] == .string(call) }.isEmpty, "\(call) landed")
    }

    /// The creates the router sent to deliver results (a create owed and flushed later keeps its origin).
    private func resultCreates(_ h: R2BHarness) -> [ProbeRecord] {
        h.records("tool_create_sent").filter { $0.data["origin"]?.stringValue == "quick_result" }
    }

    private func delivered(_ h: R2BHarness, _ call: String) -> [ProbeRecord] {
        h.records("quick_delivered").filter { $0.data["call_id"] == .string(call) }
    }

    /// The floor stays free for `seconds` of real time while the router ticks (anything owed would go).
    private func idle(_ h: R2BHarness, _ seconds: Double = 1) async {
        graceOver(h)
        await h.wait(seconds: seconds) { false }
    }

    /// Personal quiet off: "Still checking." may be spoken and several results may share one reply.
    private func quietOff(_ h: R2BHarness) {
        var x = h.conversation.experience
        x.personalQuiet = false
        h.conversation.experience = x
    }

    /// He talks to someone else (the speech started earlier, as `item`): the model declines it with wait_for_user.
    private func sideTalk(_ h: R2BHarness, _ item: String, response: String) {
        h.server(.speechStopped(itemId: item, audioEndMs: nil))
        h.server(.responseCreated(responseId: response))
        h.server(.inputTranscriptCompleted(itemId: item, transcript: "Could you pass me the sugar, please?"))
        h.server(.responseDone(responseId: response, status: "completed", functionCalls: [
            RealtimeFunctionCall(callId: "call_wait_" + item, name: "wait_for_user", arguments: "{}", itemId: nil,
                                 responseId: response)]))
    }

    /// He asks privately for a price ("Privately, …"); the model says "Checking." and calls quick_search (held).
    private func askPrivately(_ h: R2BHarness) async {
        turn(h, "item_priv", "Privately, how much is a flat white at the Quay Street cafe?", response: "resp_priv")
        reply(h, "resp_priv", said: "Checking.", calls: [search("call_priv", "Quay Street cafe flat white price",
                                                                label: "Cafe prices", in: "resp_priv")])
        await h.wait { self.route.heldCount == 1 }
        XCTAssertEqual(route.heldCount, 1, "setup: the private search is out")
    }

    /// The closing line of a private ask's result that goes without a word (literal, so it also runs on the code before).
    private static let privateSince = "The wearer asked for this privately and has said other things since"

    /// The creates that gave a result again after its reply was cut off before it was heard.
    private func redeliveries(_ h: R2BHarness) -> [ProbeRecord] {
        h.records("tool_create_sent").filter { $0.data["origin"]?.stringValue == "result_redelivery" }
    }

    /// Ticks until a delivery starts, and returns at once, before its card's task runs (the card is still going up).
    private func deliveryStarts(_ h: R2BHarness) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            graceOver(h)
            h.tools.tick()
            if h.tools.debugDeliveriesRunningForTests > 0 { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    /// The result lands during his side talk and its delivery's create goes; then he starts talking again just as its
    /// reply is created: the phone cancels that reply (a collision, A4) and owes the result again.
    private func resultOwedAgainAfterACollision(_ h: R2BHarness, nextItem: String) async {
        h.server(.speechStarted(itemId: "item_st", audioStartMs: nil))
        await land(h, "Pret", call: "call_pret")
        sideTalk(h, "item_st", response: "resp_st")
        await h.settle(0.15)   // its batch reports the decline while the side talk is still the current item
        graceOver(h)
        await h.wait { !self.resultCreates(h).isEmpty }
        XCTAssertEqual(resultCreates(h).count, 1, "setup: the delivery's create")
        h.server(.speechStarted(itemId: nextItem, audioStartMs: nil))
        h.server(.responseCreated(responseId: "resp_d1"))
        XCTAssertFalse(h.records("tool_create_collision").isEmpty, "setup: the collision cancel")
        h.server(.responseDone(responseId: "resp_d1", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
    }

    // MARK: A cancelled search says nothing

    /// "Cancel that" while the result is already in but not said yet (it landed while he was saying it): the search is
    /// cancelled, so nothing is said and no card goes up. Before, only a check still running could be cancelled, and the
    /// result was said right after his "cancel that".
    func testCancelThatAfterTheResultLandedSaysNothing() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        h.server(.speechStarted(itemId: "item_cancel", audioStartMs: nil))
        await land(h, "Pret", call: "call_pret")
        XCTAssertTrue(delivered(h, "call_pret").isEmpty, "never while he is talking")
        h.server(.speechStopped(itemId: "item_cancel", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_cancel"))
        h.server(.inputTranscriptCompleted(itemId: "item_cancel", transcript: "Aster, cancel that."))
        reply(h, "resp_cancel", said: "Okay.")
        await idle(h)
        XCTAssertEqual(h.records("quick_cancel").last?.data["call_id"], .string("call_pret"), "the search is cancelled")
        XCTAssertTrue(resultCreates(h).isEmpty, "nothing is said")
        XCTAssertTrue(delivered(h, "call_pret").isEmpty, "and nothing is delivered")
        XCTAssertNil(h.lens.debugCardIdForTests, "no card goes up")
    }

    /// "Cancel that" on a comparison cancels every option (its searches answer one request): nothing is said when they
    /// land. Before, only the newest was cancelled and the other was said on its own.
    func testCancelThatOnAComparisonCancelsEveryOption() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askBoth(h)
        turn(h, "item_cancel", "Aster, cancel that.", response: "resp_cancel")
        reply(h, "resp_cancel", said: "Okay.")
        XCTAssertEqual(Set(h.records("quick_cancel").compactMap { $0.data["call_id"]?.stringValue }), ["call_p", "call_c"],
                       "both options are cancelled")
        route.release("Pret")
        route.release("Costa")
        await idle(h)
        XCTAssertTrue(resultCreates(h).isEmpty, "nothing is said")
        XCTAssertTrue(h.records("quick_delivered").isEmpty, "nothing is delivered")
    }

    // MARK: A Stop or "never mind" says nothing more (the search runs on: a Stop is a speech stop, T4)

    /// "Never mind" while the search still runs: the search runs on and its card goes on the lens when it lands, without a
    /// word. Before, its result was said a few seconds after his "never mind".
    func testNeverMindWhileTheSearchRunsSaysNothingWhenItLands() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        turn(h, "item_nm", "Never mind.", response: "resp_nm")
        h.server(.responseDone(responseId: "resp_nm", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        XCTAssertEqual(route.heldCount, 1, "a Stop is a speech stop: the search runs on")
        await land(h, "Pret", call: "call_pret")
        await idle(h)
        XCTAssertTrue(resultCreates(h).isEmpty, "nothing is said")
        XCTAssertEqual(delivered(h, "call_pret").count, 1)
        XCTAssertEqual(delivered(h, "call_pret").last?.data["spoken"], .bool(false), "delivered without a word")
        XCTAssertEqual(delivered(h, "call_pret").last?.data["card"], .bool(true), "its card is on the lens")
        let message = h.injected.last { $0.contains("quick_result call_pret ") } ?? ""
        XCTAssertTrue(message.contains("The wearer stopped Aster before this was said: do not mention it unless they ask."),
                      message)
    }

    /// A Stop pinch while a result waits for the floor (it landed during Aster's reply to something else he said): what
    /// Aster was about to say goes with the Stop (Build A T4), this result too: it goes on the lens without a word.
    /// Before, it was said as soon as the floor came back after the Stop.
    func testAStopPinchWhileAResultWaitsSaysNothing() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        turn(h, "item_ok", "Hmm, okay.", response: "resp_ok")
        h.server(.outputTranscriptDelta(responseId: "resp_ok", delta: "Sure, one moment."))
        await land(h, "Pret", call: "call_pret")
        XCTAssertTrue(delivered(h, "call_pret").isEmpty, "never over Aster's reply")
        h.conversation.handle(lensAction: .stop, frameId: "state:speaking", source: .lens)
        h.server(.responseDone(responseId: "resp_ok", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        await idle(h)
        XCTAssertTrue(resultCreates(h).isEmpty, "nothing is said after the Stop")
        XCTAssertEqual(delivered(h, "call_pret").last?.data["spoken"], .bool(false), "delivered without a word")
    }

    // MARK: A re-asked search is said once

    /// He asks again while it runs, and the model calls quick_search again with the same query: one task (no second
    /// search), said once, as the answer to the question he is on (no lead-in). Before, his repeat counted as "moved on"
    /// and the result went to a silent card: never said at all.
    func testAReAskedSearchIsSaidOnce() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        turn(h, "item_again", "Sorry, how much is the Pret flat white?", response: "resp_again")
        reply(h, "resp_again", said: "Still checking.", calls: [search("call_again", "Pret flat white price",
                                                                         label: "Pret prices", in: "resp_again")])
        await h.wait { !h.records("quick_same_query").isEmpty }
        await land(h, "Pret", call: "call_pret")
        graceOver(h)
        await h.wait { !self.delivered(h, "call_pret").isEmpty }
        await idle(h)
        XCTAssertEqual(route.seenQueries.count, 1, "one task: no second search")
        XCTAssertEqual(resultCreates(h).count, 1, "said once")
        XCTAssertEqual(h.records("quick_delivered").count, 1)
        XCTAssertEqual(delivered(h, "call_pret").last?.data["moved_on"], .bool(false), "the question he is on")
    }

    /// He asks again after the result landed (while he was asking) but before it was said: still the same task, so no
    /// second search, and it is said once. Before, a second search started for the same question.
    func testAReAskAfterTheResultLandedIsSaidOnceWithNoSecondSearch() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        h.server(.speechStarted(itemId: "item_again", audioStartMs: nil))
        await land(h, "Pret", call: "call_pret")
        h.server(.speechStopped(itemId: "item_again", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_again"))
        h.server(.inputTranscriptCompleted(itemId: "item_again", transcript: "Sorry, how much is the Pret flat white?"))
        reply(h, "resp_again", said: nil, calls: [search("call_again", "Pret flat white price", label: "Pret prices",
                                                         in: "resp_again")])
        await h.wait { !h.records("quick_same_query").isEmpty || self.route.seenQueries.count > 1 }
        graceOver(h)
        await h.wait { !self.delivered(h, "call_pret").isEmpty }
        await idle(h)
        XCTAssertEqual(route.seenQueries.count, 1, "no second search")
        XCTAssertEqual(resultCreates(h).count, 1, "said once")
        XCTAssertEqual(h.records("quick_delivered").count, 1)
    }

    /// He asks again in other words while it runs, and the model words its second search differently ("price of a flat
    /// white at Pret" after "Pret flat white price"): still one task (no second search), said once, as the answer to the
    /// question he is on. Before (the skeptic's K4), only an identical query was the same task: two searches ran and the
    /// answer was said twice, the older led in.
    func testAReAskInOtherWordsIsOneTaskAndSaidOnce() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        turn(h, "item_again", "Sorry, what does a flat white cost at Pret?", response: "resp_again")
        reply(h, "resp_again", said: "Still checking.", calls: [search("call_again", "price of a flat white at Pret",
                                                                         label: "Pret prices", in: "resp_again")])
        await h.wait { !h.records("quick_same_query").isEmpty || self.route.seenQueries.count > 1 }
        XCTAssertEqual(route.seenQueries.count, 1, "one task: no second search")
        await land(h, "Pret", call: "call_pret")
        graceOver(h)
        await h.wait { !self.delivered(h, "call_pret").isEmpty }
        h.tick(advancing: ToolRouter.deliverySpacing)
        await idle(h)
        XCTAssertEqual(resultCreates(h).count, 1, "said once")
        XCTAssertEqual(h.records("quick_delivered").count, 1)
        XCTAssertEqual(delivered(h, "call_pret").last?.data["moved_on"], .bool(false), "the question he is on: no lead-in")
    }

    /// The boundary: the other option of a comparison asked for in a later response ("Costa flat white price" after
    /// "Pret flat white price", the one-after-another pattern of S1031) is a search of its own, never the same task (a
    /// pin: this held before).
    func testAnotherOptionAskedLaterIsASearchOfItsOwn() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        turn(h, "item_costa", "And how much is it at Costa?", response: "resp_costa")
        reply(h, "resp_costa", said: "Checking Costa.", calls: [search("call_costa", "Costa flat white price",
                                                                        label: "Costa prices", in: "resp_costa")])
        await h.wait { self.route.heldCount == 2 }
        XCTAssertEqual(route.seenQueries.count, 2, "two searches")
        XCTAssertTrue(h.records("quick_same_query").isEmpty, "never taken for the Pret task")
    }

    /// The words of the lead-in line (QuickMessage.spokenSinceLine), literal so the test also runs on the code before it.
    private static let leadIn = "The wearer has said other things since asking for this. Say it now anyway: begin with a few "
        + "words that name what it answers (for example \"On <the topic>:\"), then give it."

    // MARK: Searches run in the background and are said when done (the founder, 27 Oct)

    /// He asks for the Pret price, then asks something else while it runs; the result lands during that answer. His
    /// side question is answered first, then the result is said at once, with its card, the result chime and a few
    /// words naming what it answers. Before, it went to a silent card ("moved on") and he never heard it.
    func testASideQuestionIsAnsweredThenTheResultIsSaidWithItsLeadIn() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        turn(h, "item_side", "What's the weather like in Leeds today?", response: "resp_side")
        h.server(.outputTranscriptDelta(responseId: "resp_side", delta: "Dry and about fourteen degrees."))
        await land(h, "Pret", call: "call_pret")
        XCTAssertTrue(resultCreates(h).isEmpty, "never over his answer")
        XCTAssertTrue(delivered(h, "call_pret").isEmpty)
        h.server(.responseDone(responseId: "resp_side", status: "completed", functionCalls: []))
        graceOver(h)
        await h.wait { !self.delivered(h, "call_pret").isEmpty }
        XCTAssertEqual(resultCreates(h).count, 1, "said once his side answer is done")
        let message = h.injected.last { $0.contains("quick_result call_pret ") } ?? ""
        XCTAssertTrue(message.contains(Self.leadIn), message)
        XCTAssertTrue(message.contains(QuickMessage.continuationLine), message)
        XCTAssertFalse(message.contains("do not mention"), message)
        let d = delivered(h, "call_pret").last
        XCTAssertEqual(d?.data["spoken"], .bool(true))
        XCTAssertEqual(d?.data["moved_on"], .bool(true), "he had asked something else")
        XCTAssertEqual(d?.data["lead_in"], .bool(true))
        XCTAssertEqual(d?.data["card"], .bool(true), "with its card")
        XCTAssertTrue(h.earcons.played.contains(.result), "and the result chime")
    }

    /// The result lands while he is talking (a new question): never over him, never over the reply to him, then said
    /// right after, with its lead-in. Before, it went to a silent card.
    func testAResultThatLandsWhileHeTalksIsSaidRightAfter() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        h.server(.speechStarted(itemId: "item_more", audioStartMs: nil))
        await land(h, "Pret", call: "call_pret")
        await h.wait(seconds: 0.4) { false }
        XCTAssertTrue(resultCreates(h).isEmpty, "never while he talks")
        h.server(.speechStopped(itemId: "item_more", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_more"))
        h.server(.inputTranscriptCompleted(itemId: "item_more", transcript: "And is it open on Sunday?"))
        h.server(.outputTranscriptDelta(responseId: "resp_more", delta: "Yes, from nine."))
        graceOver(h)
        await h.wait(seconds: 0.4) { false }
        XCTAssertTrue(resultCreates(h).isEmpty, "nor over the reply to him")
        h.server(.responseDone(responseId: "resp_more", status: "completed", functionCalls: []))
        await h.wait { !self.delivered(h, "call_pret").isEmpty }
        XCTAssertEqual(resultCreates(h).count, 1, "said right after")
        XCTAssertEqual(delivered(h, "call_pret").last?.data["lead_in"], .bool(true))
        XCTAssertEqual(delivered(h, "call_pret").last?.data["spoken"], .bool(true))
    }

    /// Side talk while it runs (the model declined it: not for Aster) is not his asking something else: the result is
    /// said once he stops, with no lead-in, as before (a pin: this held before the change).
    func testSideTalkIsNotAskingSomethingElse() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        h.server(.speechStarted(itemId: "item_st", audioStartMs: nil))
        await land(h, "Pret", call: "call_pret")
        h.server(.speechStopped(itemId: "item_st", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_st"))
        h.server(.inputTranscriptCompleted(itemId: "item_st", transcript: "Could you pass me the sugar, please?"))
        h.server(.responseDone(responseId: "resp_st", status: "completed", functionCalls: [
            RealtimeFunctionCall(callId: "call_wait", name: "wait_for_user", arguments: "{}", itemId: nil,
                                 responseId: "resp_st")]))
        graceOver(h)
        await h.wait { !self.delivered(h, "call_pret").isEmpty }
        XCTAssertEqual(resultCreates(h).count, 1, "said once he stops")
        let message = h.injected.last { $0.contains("quick_result call_pret ") } ?? ""
        XCTAssertFalse(message.contains(Self.leadIn), message)
        XCTAssertEqual(delivered(h, "call_pret").last?.data["moved_on"], .bool(false), "side talk is not a request")
    }

    /// "Never mind" is about the request he is on: he asked for the price, then asked something else and got its answer,
    /// then said "never mind". The price search was not what he called off: it is still said when it lands, with its
    /// lead-in (the boundary of the spoken stop's rule).
    func testNeverMindAfterANewerAnswerLeavesTheEarlierSearchToBeSaid() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        turn(h, "item_side", "What's the weather like in Leeds today?", response: "resp_side")
        reply(h, "resp_side", said: "Dry and about fourteen degrees.")
        turn(h, "item_nm", "Never mind.", response: "resp_nm")
        h.server(.responseDone(responseId: "resp_nm", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        XCTAssertTrue(h.records("quick_silenced").isEmpty, "not the request he is on")
        await land(h, "Pret", call: "call_pret")
        graceOver(h)
        await h.wait { !self.delivered(h, "call_pret").isEmpty }
        XCTAssertEqual(resultCreates(h).count, 1, "still said")
        XCTAssertEqual(delivered(h, "call_pret").last?.data["lead_in"], .bool(true))
    }

    /// A comparison he asked for before his side question: when both options are in and his side answer is done, they
    /// are said together, once, with one lead-in for the comparison (in its note) and the compare card. Before, the
    /// whole comparison went silent ("moved on").
    func testAComparisonAskedBeforeASideQuestionIsSaidTogetherWithOneLeadIn() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askBoth(h)
        turn(h, "item_side", "What's the weather like in Leeds today?", response: "resp_side")
        h.server(.outputTranscriptDelta(responseId: "resp_side", delta: "Dry and about fourteen degrees."))
        await land(h, "Pret", call: "call_p")
        await land(h, "Costa", call: "call_c")
        XCTAssertTrue(resultCreates(h).isEmpty, "never over his answer")
        h.server(.responseDone(responseId: "resp_side", status: "completed", functionCalls: []))
        graceOver(h)
        await h.wait { !h.records("quick_delivered").isEmpty && !h.records("quick_group_card").isEmpty }
        await idle(h)
        XCTAssertEqual(resultCreates(h).count, 1, "one reply for the comparison")
        XCTAssertEqual(h.records("quick_delivered").count, 1, "delivered once, together")
        XCTAssertEqual(h.records("quick_delivered").last?.data["group"], .int(2))
        XCTAssertEqual(h.records("quick_delivered").last?.data["lead_in"], .bool(true))
        let notes = h.injected.filter { $0.contains("quick results answer one question together") }
        XCTAssertEqual(notes.count, 1, "one compare note")
        XCTAssertTrue(notes.first?.contains("a few words that name what they answer") ?? false, notes.first ?? "none")
        let members = h.injected.filter { $0.contains("quick_result call_p ") || $0.contains("quick_result call_c ") }
        XCTAssertEqual(members.count, 2)
        XCTAssertFalse(members.contains { $0.contains(Self.leadIn) }, "one lead-in, in the note, never one per option")
        XCTAssertEqual(h.records("quick_group_card").last?.data["sent"], .bool(true), "with the compare card")
    }

    // MARK: A comparison: together once all are in, or a few seconds after the first, then a late one on its own

    /// Both options land within a few seconds of each other: said once, together (one reply, one note, the compare card
    /// with both rows). A pin: this held before (the comparison waited for every option).
    func testATwoSearchComparisonIsSaidOnceTogether() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askBoth(h)
        await land(h, "Pret", call: "call_p")
        graceOver(h)
        h.tick(advancing: 1)
        XCTAssertTrue(h.records("quick_delivered").isEmpty, "the other option is still coming")
        await land(h, "Costa", call: "call_c")
        await h.wait { !h.records("quick_group_card").isEmpty }
        await idle(h)
        XCTAssertEqual(resultCreates(h).count, 1, "one reply for both")
        XCTAssertEqual(h.records("quick_delivered").count, 1, "said once")
        XCTAssertEqual(h.records("quick_delivered").last?.data["group"], .int(2), "together")
        XCTAssertEqual(h.injected.filter { $0.contains("quick results answer one question together") }.count, 1)
        XCTAssertEqual(h.records("quick_group_card").last?.data["rows"], .int(2), "Pret and Costa on one card")
    }

    /// The second option is slow: the first is said a few seconds after it lands (3 s, QuickGroup.togetherHold), not
    /// when the slow one finally lands, and the late one runs on and is said on its own when it lands. Before, the first
    /// waited for it, up to the lead's 15 s deadline (too slow).
    func testALateOptionIsSaidOnItsOwnAfterTheFirst() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askBoth(h)
        await land(h, "Pret", call: "call_p")
        graceOver(h)
        h.tick(advancing: 1)
        XCTAssertTrue(h.records("quick_delivered").isEmpty, "a few seconds for the other option")
        h.tick(advancing: 2.2)   // past the 3 s together hold after the first answer
        await h.wait { !self.delivered(h, "call_p").isEmpty }
        XCTAssertEqual(resultCreates(h).count, 1, "the first is said")
        XCTAssertEqual(route.heldCount, 1, "while the other still runs: never cancelled")
        XCTAssertTrue(delivered(h, "call_c").isEmpty)
        h.server(.responseCreated(responseId: "resp_d1"))
        reply(h, "resp_d1", said: "Pret is three ninety-five.")
        await land(h, "Costa", call: "call_c")
        graceOver(h)
        h.tick(advancing: ToolRouter.deliverySpacing)
        await h.wait { !self.delivered(h, "call_c").isEmpty }
        await idle(h)
        XCTAssertEqual(resultCreates(h).count, 2, "the late one on its own")
        XCTAssertEqual(h.records("quick_delivered").count, 2, "each said once")
    }

    /// The second option is slow, so the first is said alone a few seconds after it lands: its message says the other is
    /// still being checked and follows by itself (never "call quick_search for the rest"), and the late one's message
    /// says it completes the comparison. If the model searches the other again anyway, in other words, it is the same
    /// task. Before (the skeptic's K5), the first option's message asked for a search of the rest, a second Costa search
    /// started, and the late one's message had no word of the comparison.
    func testAComparisonSaidInPartsNeverSendsTheModelSearchingAgain() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askBoth(h)
        await land(h, "Pret", call: "call_p")
        graceOver(h)
        h.tick(advancing: QuickGroup.togetherHold + 0.2)
        await h.wait { !self.delivered(h, "call_p").isEmpty }
        XCTAssertEqual(route.heldCount, 1, "setup: Costa still runs")
        let first = h.injected.last { $0.contains("quick_result call_p ") } ?? ""
        XCTAssertFalse(first.contains("call quick_search for the rest in this same response"), first)
        XCTAssertTrue(first.contains("\"Costa flat white price\"") && first.contains("follows by itself"), first)
        h.server(.responseCreated(responseId: "resp_d1"))
        reply(h, "resp_d1", said: "Pret is three ninety-five; Costa is coming.",
              calls: [search("call_c2", "Costa flat white cost", label: "Costa", in: "resp_d1")])
        await h.wait(seconds: 1) { self.route.seenQueries.count > 2 }
        XCTAssertEqual(route.seenQueries.count, 2, "no third search")
        await land(h, "Costa", call: "call_c")
        graceOver(h)
        h.tick(advancing: ToolRouter.deliverySpacing)
        await h.wait { !self.delivered(h, "call_c").isEmpty }
        await idle(h)
        let late = h.injected.last { $0.contains("quick_result call_c ") } ?? ""
        XCTAssertTrue(late.contains("\"Pret flat white price\" was already given"), "it completes the comparison: \(late)")
        XCTAssertFalse(late.contains("call quick_search for the rest in this same response"), late)
        XCTAssertEqual(resultCreates(h).count, 2, "each option said once")
    }

    /// Three options, the third slow: the two in hand are said together after the hold, and their compare note says the
    /// third is still being checked and follows by itself; the third is said alone when it lands, as the rest of the
    /// comparison. Before (the skeptic's K12), neither the note nor the options' messages said the third was coming, and
    /// the third's message asked for a search of "the rest".
    func testALateThirdOptionIsSaidAsTheRestOfTheComparison() async {
        let h = await harness()
        defer { h.cleanUp() }
        turn(h, "item_cmp3", "Aster, where is a flat white cheapest: Pret, Costa or Nero?", response: "resp_cmp3")
        reply(h, "resp_cmp3", said: "Checking all three.", calls: [
            search("call_p", "Pret flat white price", label: "Pret", in: "resp_cmp3"),
            search("call_c", "Costa flat white price", label: "Costa", in: "resp_cmp3"),
            search("call_n", "Nero flat white price", label: "Nero", in: "resp_cmp3")])
        await h.wait { self.route.heldCount == 3 }
        XCTAssertEqual(route.heldCount, 3, "setup: all three out")
        await land(h, "Pret", call: "call_p")
        graceOver(h)
        h.tick(advancing: 1)
        await land(h, "Costa", call: "call_c")
        graceOver(h)
        h.tick(advancing: 2.2)
        await h.wait { !h.records("quick_group_card").isEmpty }
        XCTAssertEqual(h.records("quick_delivered").last?.data["group"], .int(2), "the two in hand, together")
        let note = h.injected.last { $0.contains("quick results answer one question together") } ?? ""
        XCTAssertTrue(note.contains("\"Nero flat white price\"") && note.contains("follows by itself"), note)
        let pair = h.injected.filter { $0.contains("quick_result call_p ") || $0.contains("quick_result call_c ") }
        XCTAssertFalse(pair.contains { $0.contains("call quick_search for the rest in this same response") }, "\(pair)")
        h.server(.responseCreated(responseId: "resp_d1"))
        reply(h, "resp_d1", said: "Costa is cheaper than Pret; Nero is coming.")
        await land(h, "Nero", call: "call_n")
        graceOver(h)
        h.tick(advancing: ToolRouter.deliverySpacing)
        await h.wait { !self.delivered(h, "call_n").isEmpty }
        await idle(h)
        let nero = h.injected.last { $0.contains("quick_result call_n ") } ?? ""
        XCTAssertTrue(nero.contains("\"Pret flat white price\" and \"Costa flat white price\" were already given"), nero)
        XCTAssertFalse(nero.contains("call quick_search for the rest in this same response"), nero)
        XCTAssertEqual(resultCreates(h).count, 2, "the pair once, then Nero once")
    }

    /// A comparison that runs long gets one status line for the request, never one per option (personal quiet off, where
    /// "Still checking." may be spoken). Before, each option's 8 s timer asked for its own.
    func testAComparisonThatRunsLongGetsOneStatusLine() async {
        let h = await harness()
        defer { h.cleanUp() }
        var x = h.conversation.experience
        x.personalQuiet = false
        h.conversation.experience = x
        await askBoth(h)
        graceOver(h)
        h.tick(advancing: QuickDeadline.stillCheckingAfter + 0.1)
        h.tick()
        XCTAssertEqual(h.records("quick_still_checking").count, 1, "one status line for the comparison")
        XCTAssertEqual(h.injected.filter { $0.contains(": still checking \"") }.count, 1)
    }

    // MARK: Comparisons search every option at once

    /// One response's searches go out at once (the second never queued behind the first), with one wire group key, and
    /// both start before either answers. A pin: the router already runs them concurrently (startQuick returns at once).
    func testAComparisonsSearchesGoOutAtOnce() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askBoth(h)
        XCTAssertEqual(route.mostHeldAtOnce, 2, "both requests out together")
        XCTAssertEqual(h.records("quick_start").count, 2)
        XCTAssertTrue(h.records("quick_result").isEmpty, "both started before either answered")
        let keys = route.seenGroupKeys
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(Set(keys.compactMap { $0 }).count, 1, "one group key for the response's searches")
        XCTAssertEqual(keys.compactMap { $0 }.count, 2, "both carry it")
    }

    // MARK: A result he got another way is never said again (fix-up: the skeptic's K3)

    /// The result lands while he asks what it found, and the model fetches it with task_result (its Tasks line says
    /// "done, not yet given") and says it: that reply is the only time it is said. Before, the result was still waiting to
    /// be said, so a second reply gave it again, led in.
    func testATaskResultReplyIsTheOnlyTimeAWaitingResultIsSaid() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        let number = h.tools.board.task(id: "call_pret")?.number ?? 1
        h.server(.speechStarted(itemId: "item_q2", audioStartMs: nil))
        await land(h, "Pret", call: "call_pret")
        h.server(.speechStopped(itemId: "item_q2", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_q2"))
        h.server(.inputTranscriptCompleted(itemId: "item_q2", transcript: "What did the Pret check find?"))
        let fetch = RealtimeFunctionCall(callId: "call_tr", name: "task_result", arguments: "{\"task\":\(number)}",
                                         itemId: nil, responseId: "resp_q2")
        h.server(.responseDone(responseId: "resp_q2", status: "completed", functionCalls: [fetch]))
        await h.wait { h.records("tool_create_sent").contains { $0.data["origin"]?.stringValue == "tools" } }
        XCTAssertTrue(h.records("tool_create_sent").contains { $0.data["origin"]?.stringValue == "tools" },
                      "setup: the task_result reply's create")
        XCTAssertTrue(resultCreates(h).isEmpty, "setup: the delivery had not gone first")
        h.server(.responseCreated(responseId: "resp_tr"))
        reply(h, "resp_tr", said: "A Pret flat white is three ninety-five.")
        await idle(h, 2)
        XCTAssertTrue(resultCreates(h).isEmpty, "said once, by the task_result reply, never again by the delivery")
        XCTAssertTrue(h.records("quick_delivered").isEmpty, "never delivered on top")
        XCTAssertEqual(h.records("quick_given").last?.data["via"], .string("task_result"))
        XCTAssertEqual(h.tools.board.task(id: "call_pret")?.opened, true, "its line is given")
    }

    /// The result lands while Aster answers something else he asked; its line shows ✓ with Open on the panel, and he
    /// pinches Open: its card goes up and it is not said afterwards (he has it). Before, it was said too once the floor
    /// freed, led in, with its card sent again.
    func testOpeningAWaitingResultOnTheLensKeepsItFromBeingSaid() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        turn(h, "item_side", "What's the weather like in Leeds today?", response: "resp_side")
        h.server(.outputTranscriptDelta(responseId: "resp_side", delta: "Dry and about fourteen degrees."))
        await land(h, "Pret", call: "call_pret")
        XCTAssertEqual(h.tools.board.task(id: "call_pret")?.state, .done, "setup: ✓ and Open on the panel while it waits")
        h.conversation.handle(lensAction: .open, frameId: "panel", source: .lens)
        await h.wait { !h.records("task_open").isEmpty }
        XCTAssertEqual(h.records("task_open").last?.data["source"], .string("lens"), "setup: his Open put its card up")
        h.server(.responseDone(responseId: "resp_side", status: "completed", functionCalls: []))
        await idle(h, 2)
        XCTAssertTrue(resultCreates(h).isEmpty, "not said after he opened it")
        XCTAssertTrue(h.records("quick_delivered").isEmpty, "never delivered on top")
        XCTAssertFalse(h.earcons.played.contains(.result), "no chime for it")
        XCTAssertEqual(h.records("quick_given").last?.data["via"], .string("open"))
        XCTAssertEqual(h.records("result_card").count, 1, "one card: the one he opened")
    }

    // MARK: A private ask's result is never said aloud after a clear turn (fix-up: the skeptic's K13)

    /// He asks privately for a price, then asks something else in clear, and the result lands after: it goes on the lens
    /// without a word (today's silent card), never said aloud or led in by words that name it. Before, it was said aloud
    /// after his clear question, with a lead-in naming it, although the phone knew the ask was private.
    func testAPrivateAskAnsweredAfterAClearTurnStaysOffTheVoice() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPrivately(h)
        turn(h, "item_side", "What's the weather like in Leeds today?", response: "resp_side")
        reply(h, "resp_side", said: "Dry and about fourteen degrees.")
        XCTAssertTrue(h.conversation.recentContext.log.isPrivateAsk(callId: "call_priv"), "setup: the phone knows it")
        await land(h, "Quay", call: "call_priv")
        graceOver(h)
        await h.wait { !self.delivered(h, "call_priv").isEmpty }
        await idle(h)
        XCTAssertTrue(resultCreates(h).isEmpty, "never said aloud")
        XCTAssertFalse(h.earcons.played.contains(.result), "no chime")
        let d = delivered(h, "call_priv").last
        XCTAssertEqual(d?.data["spoken"], .bool(false))
        XCTAssertEqual(d?.data["private"], .bool(true))
        XCTAssertEqual(d?.data["card"], .bool(true), "its card is on the lens")
        let message = h.injected.last { $0.contains("quick_result call_priv ") } ?? ""
        XCTAssertTrue(message.contains(Self.privateSince), message)
        XCTAssertFalse(message.contains(Self.leadIn), message)
    }

    /// The same for a comparison he asked for privately: both options land after his clear question and go on the lens
    /// without a word (no compare note asking for a reply, no chime, no create). Before, they were said together, led in.
    func testAPrivateComparisonAnsweredAfterAClearTurnStaysOffTheVoice() async {
        let h = await harness()
        defer { h.cleanUp() }
        turn(h, "item_cmp", "Privately, is a flat white cheaper at Pret or at Costa?", response: "resp_cmp")
        reply(h, "resp_cmp", said: "Checking both.",
              calls: [search("call_p", "Pret flat white price", label: "Pret", in: "resp_cmp"),
                      search("call_c", "Costa flat white price", label: "Costa", in: "resp_cmp")])
        await h.wait { self.route.heldCount == 2 }
        turn(h, "item_side", "What's the weather like in Leeds today?", response: "resp_side")
        reply(h, "resp_side", said: "Dry and about fourteen degrees.")
        await land(h, "Pret", call: "call_p")
        await land(h, "Costa", call: "call_c")
        graceOver(h)
        await h.wait { !h.records("quick_delivered").isEmpty }
        await idle(h)
        XCTAssertTrue(resultCreates(h).isEmpty, "never said aloud")
        XCTAssertEqual(h.records("quick_delivered").last?.data["group"], .int(2), "delivered once, together")
        XCTAssertEqual(h.records("quick_delivered").last?.data["spoken"], .bool(false))
        XCTAssertFalse(h.injected.contains { $0.contains("quick results answer one question together") }, "no compare note")
        XCTAssertFalse(h.earcons.played.contains(.result), "no chime")
        let members = h.injected.filter { $0.contains("quick_result call_p ") || $0.contains("quick_result call_c ") }
        XCTAssertEqual(members.count, 2)
        XCTAssertTrue(members.allSatisfy { $0.contains(Self.privateSince) }, "\(members)")
    }

    /// Personal quiet off, where results may share a reply: a private ask asked before his latest words never joins a
    /// spoken reply. It goes on the lens alone and without a word; the clear one he asked after it is said on its own.
    /// Before, both were said in one reply, the private one led in.
    func testAPrivateAskNeverSharesASpokenReply() async {
        let h = await harness()
        defer { h.cleanUp() }
        quietOff(h)
        await askPrivately(h)
        turn(h, "item_costa", "And how much is a flat white at Costa?", response: "resp_costa")
        reply(h, "resp_costa", said: "Checking that too.",
              calls: [search("call_costa", "Costa flat white price", label: "Costa prices", in: "resp_costa")])
        await h.wait { self.route.heldCount == 2 }
        h.server(.speechStarted(itemId: "item_st", audioStartMs: nil))
        await land(h, "Quay", call: "call_priv")
        await land(h, "Costa", call: "call_costa")
        sideTalk(h, "item_st", response: "resp_st")
        graceOver(h)
        await h.wait { !self.delivered(h, "call_priv").isEmpty || !self.delivered(h, "call_costa").isEmpty }
        h.tick(advancing: ToolRouter.deliverySpacing)
        await h.wait { !self.delivered(h, "call_priv").isEmpty && !self.delivered(h, "call_costa").isEmpty }
        await idle(h)
        XCTAssertFalse(h.injected.contains { $0.contains("results, in the order the wearer asked") }, "never one reply")
        XCTAssertEqual(delivered(h, "call_priv").last?.data["spoken"], .bool(false), "the private one: without a word")
        XCTAssertEqual(delivered(h, "call_costa").last?.data["spoken"], .bool(true), "the clear one is said")
        XCTAssertEqual(resultCreates(h).count, 1, "one reply: the clear one's")
    }

    // MARK: A Stop or "cancel that" reaches a result about to be said (fix-up: the skeptic's K10, K10b, K10c)

    /// The result's reply collided with his next words, so it is owed again; he pinches Stop during Aster's answer to
    /// him: it is never said after the Stop (a Stop means stop, T4). Before (the skeptic's K10c), only a result the echo
    /// guard had cut left the owed list at a Stop: this one was said right after it.
    func testAStopDropsAResultOwedAgainAfterACollision() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        await resultOwedAgainAfterACollision(h, nextItem: "item_more")
        h.server(.speechStopped(itemId: "item_more", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_more"))
        h.server(.inputTranscriptCompleted(itemId: "item_more", transcript: "Hmm, okay."))
        h.server(.outputTranscriptDelta(responseId: "resp_more", delta: "Sure."))
        h.conversation.handle(lensAction: .stop, frameId: "state:speaking", source: .lens)
        h.server(.responseDone(responseId: "resp_more", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        await idle(h, 2)
        XCTAssertTrue(redeliveries(h).isEmpty, "never said after the Stop")
        XCTAssertEqual(resultCreates(h).count, 1, "nor delivered again")
    }

    /// "Cancel that" as the result's reply is created (it collides with his words and is owed again): it is never said
    /// after his "cancel that", and the model hears it was cancelled. Before (the skeptic's K10b), it was said right after.
    func testCancelThatDropsAResultOwedAgainAfterACollision() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        await resultOwedAgainAfterACollision(h, nextItem: "item_cancel")
        h.server(.speechStopped(itemId: "item_cancel", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_cancel"))
        h.server(.inputTranscriptCompleted(itemId: "item_cancel", transcript: "Aster, cancel that."))
        reply(h, "resp_cancel", said: "Okay.")
        await idle(h, 2)
        XCTAssertTrue(redeliveries(h).isEmpty, "never said after his cancel that")
        XCTAssertTrue(h.injected.contains { $0.contains("The wearer cancelled") && $0.contains("Pret flat white price") },
                      "the model hears it was cancelled")
    }

    /// Personal quiet off: "cancel that" while the result's card is still going up (its reply not asked for yet): the
    /// card goes and nothing is said. Before (the skeptic's K10), "cancel that" could not reach it (it had left the
    /// waiting results) and its reply was said right after.
    func testCancelThatWhileTheResultsCardGoesUpSaysNothing() async {
        let h = await harness()
        defer { h.cleanUp() }
        quietOff(h)
        await askPret(h)
        h.server(.speechStarted(itemId: "item_st", audioStartMs: nil))
        await land(h, "Pret", call: "call_pret")
        sideTalk(h, "item_st", response: "resp_st")
        await h.settle(0.15)   // its batch reports the decline while the side talk is still the current item
        let started = await deliveryStarts(h)
        XCTAssertTrue(started, "setup: the delivery started, its card going up")
        h.server(.speechStarted(itemId: "item_cancel", audioStartMs: nil))
        h.server(.speechStopped(itemId: "item_cancel", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_cancel"))
        h.server(.inputTranscriptCompleted(itemId: "item_cancel", transcript: "Aster, cancel that."))
        reply(h, "resp_cancel", said: "Okay.")
        await idle(h, 1.5)
        XCTAssertTrue(resultCreates(h).isEmpty, "nothing said after his cancel that")
        XCTAssertEqual(delivered(h, "call_pret").last?.data["spoken"], .bool(false))
        XCTAssertTrue(h.injected.contains { $0.contains("The wearer cancelled") && $0.contains("Pret flat white price") })
    }

    /// Personal quiet off: "cancel that" once the card is up and its reply's create waits for him to finish: the create
    /// goes, nothing is said. Before (the skeptic's K10), its reply was said right after his "cancel that".
    func testCancelThatWhileTheResultsReplyWaitsSaysNothing() async {
        let h = await harness()
        defer { h.cleanUp() }
        quietOff(h)
        await askPret(h)
        h.server(.speechStarted(itemId: "item_st", audioStartMs: nil))
        await land(h, "Pret", call: "call_pret")
        sideTalk(h, "item_st", response: "resp_st")
        await h.settle(0.15)   // its batch reports the decline while the side talk is still the current item
        let started = await deliveryStarts(h)
        XCTAssertTrue(started, "setup: the delivery started")
        h.server(.speechStarted(itemId: "item_cancel", audioStartMs: nil))
        await h.wait { !self.delivered(h, "call_pret").isEmpty }
        XCTAssertTrue(h.records("tool_create_deferred").contains { $0.data["reason"]?.stringValue == "quick_result" },
                      "setup: its card is up and its reply waits for him")
        h.server(.speechStopped(itemId: "item_cancel", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_cancel"))
        h.server(.inputTranscriptCompleted(itemId: "item_cancel", transcript: "Aster, cancel that."))
        reply(h, "resp_cancel", said: "Okay.")
        await idle(h, 1.5)
        XCTAssertTrue(resultCreates(h).isEmpty, "nothing said after his cancel that")
        XCTAssertTrue(h.injected.contains { $0.contains("The wearer cancelled") && $0.contains("Pret flat white price") })
    }

    // MARK: A result reply he talks over before its audio is given again (fix-up: the skeptic's K16)

    /// The result's reply (asked before his weather question, so led in) is about to start when he talks over it,
    /// before any audio, and the server cuts it (turn_detected): once his new question is answered, the result is given
    /// again, once, through the one gate. Before (the skeptic's K16), only a note asked the model to fit it in "if it
    /// still fits": its card was on the lens but he was never told.
    private func resultReplyCutBeforeItsAudio(_ h: R2BHarness, by item: String) async {
        turn(h, "item_side", "What's the weather like in Leeds today?", response: "resp_side")
        reply(h, "resp_side", said: "Dry and about fourteen degrees.")
        await land(h, "Pret", call: "call_pret")
        graceOver(h)
        await h.wait { !self.resultCreates(h).isEmpty }
        XCTAssertEqual(resultCreates(h).count, 1, "setup: the lead-in delivery's create")
        h.server(.responseCreated(responseId: "resp_d1"))
        h.server(.speechStarted(itemId: item, audioStartMs: nil))
        h.server(.responseDone(responseId: "resp_d1", status: "cancelled", functionCalls: [], reason: "turn_detected"))
        XCTAssertTrue(h.records("tool_create_collision").isEmpty, "setup: the server's cut, not a collision")
    }

    func testAResultReplyHeTalksOverBeforeItsAudioIsGivenAgainOnce() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        await resultReplyCutBeforeItsAudio(h, by: "item_q3")
        h.server(.speechStopped(itemId: "item_q3", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_q3"))
        h.server(.inputTranscriptCompleted(itemId: "item_q3", transcript: "And will it rain tomorrow?"))
        XCTAssertTrue(redeliveries(h).isEmpty, "never over him or his answer")
        reply(h, "resp_q3", said: "No, dry all day.")
        graceOver(h)
        await h.wait { !self.redeliveries(h).isEmpty }
        h.server(.responseCreated(responseId: "resp_re"))
        reply(h, "resp_re", said: "On the Pret price: three ninety-five.")
        await idle(h, 2)
        XCTAssertEqual(redeliveries(h).count, 1, "given again, once")
        XCTAssertEqual(resultCreates(h).count, 1, "never a second fresh delivery")
    }

    /// The boundary: he talks over its start to say "stop": it is never given again (a Stop means stop, T4).
    func testAResultReplyHeStopsBeforeItsAudioIsNotGivenAgain() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        await resultReplyCutBeforeItsAudio(h, by: "item_stop")
        h.server(.speechStopped(itemId: "item_stop", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_stop"))
        h.server(.inputTranscriptCompleted(itemId: "item_stop", transcript: "Stop."))
        h.server(.responseDone(responseId: "resp_stop", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        await idle(h, 2)
        XCTAssertTrue(redeliveries(h).isEmpty, "never given again after his stop")
    }

    /// The boundary: a private ask's result reply he talks over before its audio is not given again after he spoke (the
    /// note only, as before): its card stays on the lens.
    func testAPrivateResultReplyHeTalksOverIsNotGivenAgain() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPrivately(h)
        await land(h, "Quay", call: "call_priv")
        graceOver(h)
        await h.wait { !self.resultCreates(h).isEmpty }
        XCTAssertEqual(resultCreates(h).count, 1, "setup: said as the answer to his question")
        h.server(.responseCreated(responseId: "resp_d1"))
        h.server(.speechStarted(itemId: "item_q3", audioStartMs: nil))
        h.server(.responseDone(responseId: "resp_d1", status: "cancelled", functionCalls: [], reason: "turn_detected"))
        h.server(.speechStopped(itemId: "item_q3", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_q3"))
        h.server(.inputTranscriptCompleted(itemId: "item_q3", transcript: "What's the weather like in Leeds today?"))
        reply(h, "resp_q3", said: "Dry and about fourteen degrees.")
        await idle(h, 2)
        XCTAssertTrue(redeliveries(h).isEmpty, "a private ask's result is never given again after a clear turn")
        XCTAssertTrue(h.injected.contains { $0.contains("The wearer spoke over quick_result call_priv") }, "the note")
    }

    // MARK: A result given again keeps its lead-in (fix-up: the skeptic's K7)

    /// The lead-in reply collides with his next words (it is created while he talks), so it is owed again: given once
    /// after his turn's reply, and its message still asks for the few words that name what it answers (he has asked two
    /// other things since). Before (the skeptic's K7), the redelivery only said "give it now in one short sentence".
    func testAResultGivenAgainAfterHisNewQuestionKeepsItsLeadIn() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        turn(h, "item_side", "What's the weather like in Leeds today?", response: "resp_side")
        reply(h, "resp_side", said: "Dry and about fourteen degrees.")
        await land(h, "Pret", call: "call_pret")
        graceOver(h)
        await h.wait { !self.resultCreates(h).isEmpty }
        XCTAssertEqual(resultCreates(h).count, 1, "setup: the lead-in delivery's create")
        h.server(.speechStarted(itemId: "item_q3", audioStartMs: nil))
        h.server(.responseCreated(responseId: "resp_d1"))
        XCTAssertFalse(h.records("tool_create_collision").isEmpty, "setup: the collision cancel")
        h.server(.responseDone(responseId: "resp_d1", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        h.server(.speechStopped(itemId: "item_q3", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_q3"))
        h.server(.inputTranscriptCompleted(itemId: "item_q3", transcript: "And will it rain tomorrow?"))
        reply(h, "resp_q3", said: "No, dry all day.")
        graceOver(h)
        await h.wait { !self.redeliveries(h).isEmpty }
        h.server(.responseCreated(responseId: "resp_re"))
        reply(h, "resp_re", said: "On the Pret price: three ninety-five.")
        await idle(h, 2)
        XCTAssertEqual(redeliveries(h).count, 1, "given again once")
        let message = h.injected.last { $0.contains("was cut off before it was heard") } ?? ""
        XCTAssertTrue(message.contains("call_pret"), message)
        XCTAssertTrue(message.contains("a few words that name what it answers"), "led in again: \(message)")
    }

    /// The boundary: a result he is still on (his words since were only "Hmm, okay.") is given again without a lead-in
    /// (a pin: this held before).
    func testAResultGivenAgainWhileHeIsStillOnItHasNoLeadIn() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        await resultOwedAgainAfterACollision(h, nextItem: "item_more")
        h.server(.speechStopped(itemId: "item_more", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_more"))
        h.server(.inputTranscriptCompleted(itemId: "item_more", transcript: "Hmm, okay."))
        reply(h, "resp_more", said: "Sure.")
        graceOver(h)
        await h.wait { !self.redeliveries(h).isEmpty }
        XCTAssertEqual(redeliveries(h).count, 1, "given again")
        let message = h.injected.last { $0.contains("was cut off before it was heard") } ?? ""
        XCTAssertTrue(message.contains("call_pret"), message)
        XCTAssertFalse(message.contains("a few words that name what it answers"), message)
    }
}

// MARK: - S1034 (finding #8): the search called before any words

extension QuickSearchBackgroundHostTests {
    /// The lookup rules now ask for quick_search before any words, then one short line at most. Both shapes the model may
    /// send for that (the call alone, or the call and then "Checking.") start the search when the response is done, and
    /// the phone adds no create for a missing preamble (the lens's searching banner is the cue). A pin: this held before.
    func testASearchCalledBeforeAnyWordsStartsAndOwesNoCreate() async {
        for words in [nil, "Checking."] as [String?] {
            let h = await harness()
            defer { h.cleanUp() }
            let tag = words ?? "no words"
            turn(h, "item_ask", "Aster, how much is a flat white at Pret?", response: "resp_ask")
            let call = search("call_pret", "Pret flat white price", label: "Pret prices", in: "resp_ask")
            h.server(.functionCallArgumentsDone(call))
            if let words { h.server(.outputTranscriptDelta(responseId: "resp_ask", delta: words)) }
            h.server(.responseDone(responseId: "resp_ask", status: "completed", functionCalls: [call]))
            await h.wait { self.route.heldCount == 1 }
            XCTAssertEqual(route.heldCount, 1, "\(tag): the search is out")
            XCTAssertEqual(h.records("quick_start").count, 1, tag)
            await h.wait(seconds: 0.8) { false }
            XCTAssertTrue(h.records("tool_create_sent").isEmpty, "\(tag): no create for the missing preamble")
            XCTAssertTrue(h.creates.isEmpty, "\(tag): no response.create at all")
            route.release("Pret")
        }
    }
}
