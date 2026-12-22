// Responsive round 2, search-lens (the review of his 27 Oct session, S1031): what the lens shows while a lookup's answer
// waits to be said, through the REAL ConversationController, ToolRouter and LensController (R2BHarness), with a quick
// route the test holds and releases by a word of its query, each answered with its own synthetic body. Synthetic
// queries, answers and timings only; no words from any log. Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

/// A quick route that holds every request until the test releases it by a word of its query, and answers it with the
/// body the test gave for that word. No network.
final class SearchLensRoute: URLProtocol, @unchecked Sendable {
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [SearchLensRoute] = []
        private var bodies: [(word: String, body: Data)] = []
        private var queries: [String] = []

        func reset() { lock.withLock { held = []; bodies = []; queries = [] } }

        /// A request whose query contains `word` is answered with `body`.
        func answer(_ word: String, with body: Data) { lock.withLock { bodies.append((word, body)) } }

        var heldCount: Int { lock.withLock { held.count } }
        var seenQueries: [String] { lock.withLock { queries } }

        fileprivate func arrived(_ stub: SearchLensRoute, query: String) {
            lock.withLock {
                held.append(stub)
                queries.append(query)
            }
        }

        fileprivate func left(_ stub: SearchLensRoute) { lock.withLock { held.removeAll { $0 === stub } } }

        fileprivate func body(for query: String) -> Data {
            lock.withLock { bodies.first { query.contains($0.word) }?.body ?? Data("{}".utf8) }
        }

        /// Answers the held requests whose query contains `word`.
        func release(_ word: String) {
            let out = lock.withLock { () -> [SearchLensRoute] in
                let hit = held.filter { $0.query.contains(word) }
                held.removeAll { $0.query.contains(word) }
                return hit
            }
            out.forEach { $0.answerLater() }
        }
    }

    static let script = Script()

    private var clientLoop: CFRunLoop?
    /// Written before `arrived` (under the script's lock), read only under it afterwards.
    fileprivate var query = ""

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        clientLoop = CFRunLoopGetCurrent()
        let body = FastRouteStub.bodyData(of: request).flatMap { JSONValue.decode($0) }
        query = body?["query"]?.stringValue ?? ""
        Self.script.arrived(self, query: query)
    }

    override func stopLoading() { Self.script.left(self) }

    /// Answered on its loading thread's run loop, as URLProtocol expects.
    fileprivate func answerLater() {
        guard let loop = clientLoop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { self.answer() }
        CFRunLoopWakeUp(loop)
    }

    private func answer() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.script.body(for: query))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Synthetic result bodies.
enum SearchLensBodies {
    /// A sure answer with its fact and visual: the phone's own fact card.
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
    /// An unsure answer with nothing for a card (no fact, no facts, no number).
    static let pretUnsure = Data("""
    {"answer":"I could not find a clear price for that.","facts":[],"unsure":true,
     "sources":[{"id":"s1","url":"https://www.pret.co.uk/en-GB/products","title":"Pret menu"}],
     "searched":true,"model":"stub","elapsedMs":900}
    """.utf8)
    /// The same for a private ask's cafe.
    static let quayUnsure = Data("""
    {"answer":"I could not find a clear price for that cafe.","facts":[],"unsure":true,
     "sources":[{"id":"s1","url":"https://example.com/quay-street","title":"Cafe page"}],
     "searched":true,"model":"stub","elapsedMs":900}
    """.utf8)
    /// A sure answer for a private ask's cafe, with its fact and visual: the phone's own fact card.
    static let quaySure = Data("""
    {"answer":"A flat white at the Quay Street cafe is £3.20.","facts":["Flat white · £3.20"],
     "sources":[{"id":"s1","url":"https://example.com/quay-street","title":"Cafe page"}],
     "searched":true,"fact":{"value":"£3.20","label":"Quay Street flat white"},
     "visual":{"type":"fact","value":"£3.20","label":"Quay Street flat white","source":"Cafe page"},
     "model":"stub","elapsedMs":900}
    """.utf8)
    /// S1031's comparison results carried facts only: no fact, no visual.
    static let pretFacts = Data("""
    {"answer":"A Pret flat white is £3.95 for a regular.","facts":["Flat white · £3.95","Oat milk · +45p","Open until 7 pm"],
     "sources":[{"id":"s1","url":"https://www.pret.co.uk/en-GB/products","title":"Pret menu"}],
     "searched":true,"model":"stub","elapsedMs":900}
    """.utf8)
    static let costaFacts = Data("""
    {"answer":"A Costa flat white is £3.40 for a small.","facts":["£3.40 for small ones","£3.85 for a medium"],
     "sources":[{"id":"s1","url":"https://www.costa.co.uk/menu","title":"Costa menu"}],
     "searched":true,"model":"stub","elapsedMs":900}
    """.utf8)
    /// A sure answer with no fact and no facts: its price is only in its words.
    static let pretAnswerOnly = Data("""
    {"answer":"A Pret flat white is £3.95.","facts":[],
     "sources":[{"id":"s1","url":"https://www.pret.co.uk/en-GB/products","title":"Pret menu"}],
     "searched":true,"model":"stub","elapsedMs":900}
    """.utf8)
    /// A sure answer with its price only in its words and no words on either side that make a label.
    static let pretItsPrice = Data("""
    {"answer":"It's £3.95.","facts":[],
     "sources":[{"id":"s1","url":"https://www.pret.co.uk/en-GB/products","title":"Pret menu"}],
     "searched":true,"model":"stub","elapsedMs":900}
    """.utf8)
    /// A sure answer whose number no card rule takes (a bound): no card of the phone's.
    static let pretFrom = Data("""
    {"answer":"A Pret flat white costs from £3.50 depending on size.","facts":[],
     "sources":[{"id":"s1","url":"https://www.pret.co.uk/en-GB/products","title":"Pret menu"}],
     "searched":true,"model":"stub","elapsedMs":900}
    """.utf8)
}

@MainActor
final class ResponsiveSearchLensHostTests: XCTestCase {
    private var route: SearchLensRoute.Script { SearchLensRoute.script }

    /// The harness with the lens on its own log (`lens_work`, `card_sent`), the route answering Pret with `pret`.
    private func harness(pret: Data = SearchLensBodies.pret) async -> R2BHarness {
        SearchLensRoute.script.reset()
        SearchLensRoute.script.answer("Pret", with: pret)
        let h = R2BHarness(quickStub: SearchLensRoute.self, lensLog: true)
        await h.start()
        return h
    }

    // MARK: Turns, replies and the floor

    /// One wearer turn as server VAD sends it: his speech, the response it started, his words.
    private func turn(_ h: R2BHarness, _ item: String, _ words: String, response: String) {
        h.server(.speechStarted(itemId: item, audioStartMs: nil))
        turnEnds(h, item, words, response: response)
    }

    /// His turn ends: the server's reply to it starts and his words land.
    private func turnEnds(_ h: R2BHarness, _ item: String, _ words: String, response: String) {
        h.server(.speechStopped(itemId: item, audioEndMs: nil))
        h.server(.responseCreated(responseId: response))
        h.server(.inputTranscriptCompleted(itemId: item, transcript: words))
    }

    /// The model's reply: its words, then its calls.
    private func reply(_ h: R2BHarness, _ response: String, said: String?, calls: [RealtimeFunctionCall] = []) {
        if let said { h.server(.outputTranscriptDelta(responseId: response, delta: said)) }
        h.server(.responseDone(responseId: response, status: "completed", functionCalls: calls))
    }

    /// Aster's reply is heard: the server's buffer and the phone's player start.
    private func audible(_ h: R2BHarness, _ response: String, says words: String) {
        h.server(.outputAudioBufferStarted(responseId: response))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        h.server(.outputTranscriptDelta(responseId: response, delta: words))
    }

    /// Aster's reply has played out: the player drains and the server's buffer stops.
    private func playedOut(_ h: R2BHarness, _ response: String) {
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.outputAudioBufferStopped(responseId: response))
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
        XCTAssertEqual(route.heldCount, 1, "setup: the search is out, held at the route")
    }

    /// The result for `word` lands (the route answers; the router logs quick_result).
    private func land(_ h: R2BHarness, _ word: String, call: String) async {
        let before = h.records("quick_result").filter { $0.data["call_id"] == .string(call) }.count
        route.release(word)
        await h.wait { h.records("quick_result").filter { $0.data["call_id"] == .string(call) }.count > before }
        XCTAssertFalse(h.records("quick_result").filter { $0.data["call_id"] == .string(call) }.isEmpty, "\(call) landed")
    }

    /// The creates the router sent to deliver results.
    private func resultCreates(_ h: R2BHarness) -> [ProbeRecord] {
        h.records("tool_create_sent").filter { $0.data["origin"]?.stringValue == "quick_result" }
    }

    private func delivered(_ h: R2BHarness, _ call: String) -> [ProbeRecord] {
        h.records("quick_delivered").filter { $0.data["call_id"] == .string(call) }
    }

    /// How the lens ended `call`'s banner (`lens_work` phase end), nil while it is up.
    private func bannerEnd(_ h: R2BHarness, _ call: String) -> String? {
        h.records("lens_work").last { $0.data["phase"] == .string("end") && $0.data["task_id"] == .string(call) }?
            .data["end_by"]?.stringValue
    }

    /// The frames the lens sent after the first `skip` sends (`card_sent`'s frame ids).
    private func framesSent(_ h: R2BHarness, after skip: Int) -> [String] {
        Array(h.records("card_sent").dropFirst(skip)).compactMap { $0.data["frame_id"]?.stringValue }
    }

    /// The lens's Searching banner is up for the lookup.
    private func bannerUp(_ h: R2BHarness) async {
        await h.wait(seconds: 3) { h.display.currentFrame?.id == LensFrames.workingCardId }
        XCTAssertEqual(h.display.currentFrame?.id, LensFrames.workingCardId, "setup: the Searching banner is on the lens")
    }

    // MARK: Finding 1: a lookup whose answer is in never keeps its "Searching" banner

    /// He keeps talking while the lookup runs and its answer lands: its banner ends at once ("ready": its line shows ✓ on
    /// the Activity panel), and the lens never draws the Searching banner again while he talks or while Aster answers
    /// him. The answer is then said at the next free floor, with its card. Before (S1031, three times), the banner was
    /// resent for 9-15 s after the answer arrived, until the answer was said, the next lookup's banner took its place, or
    /// the 15 s floor cap ran out: to him it was still searching.
    func testAnAnswerThatLandsWhileHeTalksEndsItsBannerAtOnce() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        await bannerUp(h)
        h.server(.speechStarted(itemId: "item_more", audioStartMs: nil))
        let sendsBefore = h.records("card_sent").count
        await land(h, "Pret", call: "call_pret")
        await h.wait(seconds: 1.5) { self.bannerEnd(h, "call_pret") != nil && h.display.currentFrame?.id != LensFrames.workingCardId }
        XCTAssertTrue(delivered(h, "call_pret").isEmpty, "never said while he talks")
        XCTAssertEqual(bannerEnd(h, "call_pret"), "ready", "its banner ended as its answer landed")
        XCTAssertNotEqual(h.display.currentFrame?.id, LensFrames.workingCardId, "no Searching banner over his words")
        XCTAssertEqual(h.tools.board.task(id: "call_pret")?.state, .done, "its line says it is ready")
        XCTAssertEqual(h.conversation.resultReadyTopic, "Pret prices", "Result ready · its label")
        // He finishes and Aster answers him: still no banner.
        turnEnds(h, "item_more", "And is it open on Sunday?", response: "resp_more")
        audible(h, "resp_more", says: "Yes, from nine.")
        await h.wait(seconds: 0.8) { false }
        h.server(.responseDone(responseId: "resp_more", status: "completed", functionCalls: []))
        playedOut(h, "resp_more")
        graceOver(h)
        await h.wait { !self.delivered(h, "call_pret").isEmpty }
        XCTAssertFalse(framesSent(h, after: sendsBefore).contains(LensFrames.workingCardId),
                       "the Searching banner never came back: \(framesSent(h, after: sendsBefore))")
        // Then said at the next free floor, with its card (as this branch already does).
        XCTAssertEqual(resultCreates(h).count, 1, "said once his answer was done")
        XCTAssertEqual(delivered(h, "call_pret").last?.data["spoken"], .bool(true))
        XCTAssertEqual(delivered(h, "call_pret").last?.data["card"], .bool(true), "with its card")
        XCTAssertNil(h.conversation.resultReadyTopic, "Result ready clears once it is said")
        XCTAssertNotEqual(h.conversation.notice?.id, "result_ready", "and the phone's Result ready notice with it")
    }

    /// The answer lands while Aster is answering something else he asked: its banner ends at once (the lens shows Aster
    /// speaking, never the Searching banner with a Stop rail), and the answer is said once that reply is done. Before
    /// (S1031, 13:25:59), the banner stayed through Aster's reply.
    func testAnAnswerThatLandsWhileAsterAnswersHimEndsItsBannerAtOnce() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        await bannerUp(h)
        turn(h, "item_side", "What's the weather like in Leeds today?", response: "resp_side")
        audible(h, "resp_side", says: "Dry and about fourteen degrees.")
        await h.wait(seconds: 0.6) { false }
        let sendsBefore = h.records("card_sent").count
        await land(h, "Pret", call: "call_pret")
        await h.wait(seconds: 1.5) { self.bannerEnd(h, "call_pret") != nil && h.display.currentFrame?.id != LensFrames.workingCardId }
        XCTAssertTrue(delivered(h, "call_pret").isEmpty, "never over Aster's reply")
        XCTAssertEqual(bannerEnd(h, "call_pret"), "ready", "its banner ended as its answer landed")
        XCTAssertNotEqual(h.display.currentFrame?.id, LensFrames.workingCardId, "no Searching banner while Aster speaks")
        h.server(.responseDone(responseId: "resp_side", status: "completed", functionCalls: []))
        playedOut(h, "resp_side")
        graceOver(h)
        await h.wait { !self.delivered(h, "call_pret").isEmpty }
        XCTAssertFalse(framesSent(h, after: sendsBefore).contains(LensFrames.workingCardId),
                       "the Searching banner never came back: \(framesSent(h, after: sendsBefore))")
        XCTAssertEqual(resultCreates(h).count, 1, "said once his side answer is done")
        XCTAssertEqual(delivered(h, "call_pret").last?.data["lead_in"], .bool(true), "led in: he asked something else since")
    }

    /// A comparison: while one option is still being checked the banner stays (it is still searching); once every option
    /// is in while he talks, it ends at once, and the options are said together at the next free floor. Before (S1031,
    /// 13:25:37-13:26:14), the comparison's banner never left the lens for 37.6 s although its answers were in.
    func testAComparisonWhoseOptionsAreInWhileHeTalksEndsItsBannerAtOnce() async {
        let h = await harness()
        defer { h.cleanUp() }
        route.answer("Costa", with: SearchLensBodies.costa)
        turn(h, "item_cmp", "Aster, is a flat white cheaper at Pret or at Costa?", response: "resp_cmp")
        reply(h, "resp_cmp", said: "Checking both.",
              calls: [search("call_p", "Pret flat white price", label: "Pret", in: "resp_cmp"),
                      search("call_c", "Costa flat white price", label: "Costa", in: "resp_cmp")])
        await h.wait { self.route.heldCount == 2 }
        XCTAssertEqual(route.heldCount, 2, "setup: both searches are out")
        await bannerUp(h)
        h.server(.speechStarted(itemId: "item_more", audioStartMs: nil))
        await land(h, "Pret", call: "call_p")
        await h.wait(seconds: 0.6) { false }
        XCTAssertEqual(h.display.currentFrame?.id, LensFrames.workingCardId, "one option still being checked: still searching")
        XCTAssertNil(bannerEnd(h, "call_c"))
        await land(h, "Costa", call: "call_c")
        await h.wait(seconds: 1.5) { h.display.currentFrame?.id != LensFrames.workingCardId }
        XCTAssertNotEqual(h.display.currentFrame?.id, LensFrames.workingCardId, "both in: no Searching banner over his words")
        XCTAssertTrue(h.records("lens_work").contains { $0.data["phase"] == .string("end") && $0.data["end_by"] == .string("ready") },
                      "the comparison's banner ended as its answers were in")
        XCTAssertTrue(h.records("quick_delivered").isEmpty, "never said while he talks")
        XCTAssertEqual(h.tools.board.task(id: "call_p")?.state, .done)
        XCTAssertEqual(h.tools.board.task(id: "call_c")?.state, .done)
        turnEnds(h, "item_more", "Hmm, okay.", response: "resp_more")
        reply(h, "resp_more", said: "Sure.")
        graceOver(h)
        await h.wait { !h.records("quick_delivered").isEmpty }
        XCTAssertEqual(h.records("quick_delivered").last?.data["group"], .int(2), "said together")
        XCTAssertEqual(resultCreates(h).count, 1)
    }

    /// The boundary (a pin: this held before): an answer that lands at a free floor is said at once, and its card
    /// replaces the banner in the same send, with no "ready" frame in between.
    func testAnAnswerThatLandsAtAFreeFloorReplacesItsBannerInOneSend() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        await bannerUp(h)
        graceOver(h)
        await land(h, "Pret", call: "call_pret")
        await h.wait { !self.delivered(h, "call_pret").isEmpty && self.bannerEnd(h, "call_pret") != nil }
        XCTAssertEqual(bannerEnd(h, "call_pret"), "card", "the card took the banner's place")
        XCTAssertEqual(resultCreates(h).count, 1)
        XCTAssertNil(h.conversation.resultReadyTopic)
    }

    // MARK: Finding 4: a finished line with nothing behind it never stays "ready"

    /// The lens's Activity panel frame.
    private var panel: String { LensFrameDeriver.panelFrameId }

    /// He says "never mind" while the lookup runs, and its answer comes back unsure, with nothing for a card: it goes
    /// without a word and without a card, and its line is given at once: nothing says "ready" with nothing to open, and his
    /// listening screen stays (never the Activity panel). Before (S1031, from 13:25:59 to the end: a result delivered with
    /// neither speech nor a card), such a line stayed "ready" for 10 minutes and the panel took his listening screen's
    /// place.
    func testALookupHeCalledOffWithNothingToShowLeavesNoReadyLine() async {
        let h = await harness(pret: SearchLensBodies.pretUnsure)
        defer { h.cleanUp() }
        await askPret(h)
        turn(h, "item_nm", "Never mind.", response: "resp_nm")
        h.server(.responseDone(responseId: "resp_nm", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        await land(h, "Pret", call: "call_pret")
        graceOver(h)
        await h.wait { !self.delivered(h, "call_pret").isEmpty }
        await h.wait(seconds: 1) { false }
        XCTAssertEqual(delivered(h, "call_pret").last?.data["spoken"], .bool(false), "setup: without a word")
        XCTAssertEqual(delivered(h, "call_pret").last?.data["card"], .bool(false), "setup: nothing for a card")
        XCTAssertEqual(h.records("task_board").last?.data["ready"], .int(0), "no line says ready")
        XCTAssertFalse(h.tools.board.visible.contains { $0.id == "call_pret" }, "its line left the panel")
        XCTAssertNotEqual(h.display.currentFrame?.id, panel, "his listening screen, not the Activity panel")
        XCTAssertTrue(resultCreates(h).isEmpty, "nothing said")
    }

    /// The same for a private ask he has said other things since (it goes without a word): an unsure answer with nothing
    /// for a card leaves no "ready" line.
    func testAPrivateAskWithNothingToShowLeavesNoReadyLine() async {
        let h = await harness()
        defer { h.cleanUp() }
        route.answer("Quay", with: SearchLensBodies.quayUnsure)
        turn(h, "item_priv", "Privately, how much is a flat white at the Quay Street cafe?", response: "resp_priv")
        reply(h, "resp_priv", said: "Checking.", calls: [search("call_priv", "Quay Street cafe flat white price",
                                                                label: "Cafe prices", in: "resp_priv")])
        await h.wait { self.route.heldCount == 1 }
        XCTAssertEqual(route.heldCount, 1, "setup: the private search is out")
        turn(h, "item_side", "What's the weather like in Leeds today?", response: "resp_side")
        reply(h, "resp_side", said: "Dry and about fourteen degrees.")
        await land(h, "Quay", call: "call_priv")
        graceOver(h)
        await h.wait { !self.delivered(h, "call_priv").isEmpty }
        await h.wait(seconds: 1) { false }
        XCTAssertEqual(delivered(h, "call_priv").last?.data["private"], .bool(true), "setup: a private ask, without a word")
        XCTAssertEqual(delivered(h, "call_priv").last?.data["card"], .bool(false), "setup: nothing for a card")
        XCTAssertEqual(h.records("task_board").last?.data["ready"], .int(0), "no line says ready")
        XCTAssertNotEqual(h.display.currentFrame?.id, panel, "his listening screen, not the Activity panel")
    }

    /// The boundary (a pin: this held before): a lookup he called off whose card could not go up (the answer to his next
    /// question is on the lens) keeps its ✓ line with Open: there is something behind it, a pinch away.
    func testALookupHeCalledOffWhoseCardWaitsKeepsItsLineWithOpen() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        turn(h, "item_nm", "Never mind.", response: "resp_nm")
        h.server(.responseDone(responseId: "resp_nm", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        turn(h, "item_side", "What's the weather like in Leeds today?", response: "resp_side")
        let card = RealtimeFunctionCall(callId: "call_card", name: "show_card",
                                        arguments: #"{"kind":"answer","title":"Dry in Leeds","lines":["Cloudy later"]}"#,
                                        itemId: nil, responseId: "resp_side")
        reply(h, "resp_side", said: "Dry, cloudy later.", calls: [card])
        await h.wait { h.lens.debugCardIdForTests != nil }
        XCTAssertNotNil(h.lens.debugCardIdForTests, "setup: the weather card is on the lens")
        await land(h, "Pret", call: "call_pret")
        graceOver(h)
        await h.wait { !self.delivered(h, "call_pret").isEmpty }
        XCTAssertEqual(delivered(h, "call_pret").last?.data["card"], .bool(false), "setup: never over the newer answer")
        XCTAssertEqual(h.records("task_board").last?.data["ready"], .int(1), "its line keeps its check mark")
        XCTAssertEqual(LensFrameDeriver.panelSecondTarget(h.tools.board.items), .open, "with Open")
    }

    // MARK: Finding 3: a comparison's card keeps its values

    /// Both options of a comparison come back with facts only (no fact, no visual), as S1031's did: the phone puts ONE
    /// compare card up from each option's first fact, lens-first, and the model hears it is on the lens; no option's
    /// message asks for a card of its own. Before, the phone built no card, every option's message asked for a show_card,
    /// and the model's own compare card lost both values (13:28:56: a heading and sources only).
    func testAComparisonOfResultsWithFactsOnlyGetsThePhonesCompareCard() async {
        let h = await harness(pret: SearchLensBodies.pretFacts)
        defer { h.cleanUp() }
        route.answer("Costa", with: SearchLensBodies.costaFacts)
        turn(h, "item_cmp", "Aster, is a flat white cheaper at Pret or at Costa?", response: "resp_cmp")
        reply(h, "resp_cmp", said: "Checking both.",
              calls: [search("call_p", "Pret flat white price", label: "Pret", in: "resp_cmp"),
                      search("call_c", "Costa flat white price", label: "Costa", in: "resp_cmp")])
        await h.wait { self.route.heldCount == 2 }
        XCTAssertEqual(route.heldCount, 2, "setup: both searches are out")
        graceOver(h)
        await land(h, "Pret", call: "call_p")
        await land(h, "Costa", call: "call_c")
        await h.wait { !h.records("quick_group_card").isEmpty }
        XCTAssertEqual(h.records("quick_group_card").last?.data["sent"], .bool(true), "the phone's compare card is up")
        XCTAssertEqual(h.records("quick_group_card").last?.data["rows"], .int(2), "both options, each with its value")
        XCTAssertTrue(h.injected.contains { $0.contains("a compare card is already on the lens: \"Pret · £3.95 · Costa · £3.40…\"") },
                      "the model hears the card is up: \(h.injected.filter { $0.contains("compare card") })")
        let members = h.injected.filter { $0.contains("quick_result call_p ") || $0.contains("quick_result call_c ") }
        XCTAssertEqual(members.count, 2)
        XCTAssertFalse(members.contains { $0.contains(CardFallback.noCardLine) }, "no option asks for a card of its own")
        XCTAssertEqual(resultCreates(h).count, 1, "one reply for the comparison")
    }

    // MARK: Finding 5: a result with no card of its own: one create from the result to its spoken answer

    /// Seconds between the first `first` record and the first `second` record after it.
    private func seconds(_ h: R2BHarness, from first: ProbeRecord?, to second: ProbeRecord?) -> Double? {
        guard let a = first?.mono_ns, let b = second?.mono_ns, b >= a else { return nil }
        return Double(b - a) / 1e9
    }

    /// A result with no fact and no facts, its price only in its answer (S1031 13:20:30, the second option of the first
    /// comparison): the phone puts its own fact card up first and the model hears the card is on the lens (never asked for
    /// one), so the reply that says it comes from the one create, sent within a second of the answer landing. Before, no
    /// card was built and the model was asked to call show_card: it answered with the card alone, and its spoken answer
    /// needed a second create (4.6 s from the result to its first audio; the other spoken results took 0.6-2.4 s).
    /// Fix-up (the skeptic, finding 5): this is the lens-first path, personal quiet off; with it on (the founder's
    /// setting) the card goes beside the reply (the next test).
    func testAnAnswerWithItsPriceOnlyInItsWordsGetsThePhonesCardAndOneCreateToItsAudio() async {
        let h = await harness(pret: SearchLensBodies.pretAnswerOnly)
        defer { h.cleanUp() }
        h.conversation.experience.personalQuiet = false
        await askPret(h)
        graceOver(h)
        let createsBefore = h.creates.count
        await land(h, "Pret", call: "call_pret")
        await h.wait { !self.resultCreates(h).isEmpty }
        let message = h.injected.last { $0.contains("quick_result call_pret ") } ?? ""
        XCTAssertTrue(message.contains("The card is already on the lens: \"£3.95 · Pret flat white\". Do not call show_card"),
                      message)
        XCTAssertFalse(message.contains(CardFallback.noCardLine), "never asked for a card: \(message)")
        XCTAssertEqual(delivered(h, "call_pret").last?.data["card"], .bool(true), "the phone's own card")
        let landed = h.records("quick_result").last { $0.data["call_id"] == .string("call_pret") }
        let created = resultCreates(h).first
        if let s = seconds(h, from: landed, to: created) {
            XCTAssertLessThan(s, 1.0, "the create goes within a second of the answer")
        } else {
            XCTFail("quick_result, then tool_create_sent")
        }
        // The model says it: its audio is the first after the result, from that one create.
        h.server(.responseCreated(responseId: "resp_r1"))
        audible(h, "resp_r1", says: "A Pret flat white is three ninety-five.")
        h.server(.responseDone(responseId: "resp_r1", status: "completed", functionCalls: []))
        playedOut(h, "resp_r1")
        await h.wait(seconds: 1) { false }
        XCTAssertEqual(h.creates.count - createsBefore, 1, "one create from the result to its first audio")
    }

    /// Fix-up (the skeptic, finding 5): with personal quiet on (the founder's setting) and a slow lens (the card's send
    /// held), the phone's fallback card goes beside its reply, as personal quiet's own app card does (A18): the create
    /// goes at once, its message naming the card as on its way, and the card lands after. Before, the create waited for
    /// the card's send (S1031 had two 5 s display timeouts): the spoken answer waited up to 5 s for a slow lens.
    func testWithPersonalQuietTheFallbackCardGoesBesideItsReply() async {
        let h = await harness(pret: SearchLensBodies.pretAnswerOnly)
        defer { h.cleanUp() }
        XCTAssertTrue(h.conversation.experience.personalQuietActive, "setup: personal quiet, the founder's setting")
        await askPret(h)
        graceOver(h)
        h.display.debugHoldCardSendsForTests = true
        let createsBefore = h.creates.count
        await land(h, "Pret", call: "call_pret")
        await h.wait(seconds: 1.5) { !self.resultCreates(h).isEmpty }
        XCTAssertEqual(resultCreates(h).count, 1, "the reply's create went while the card's send is held")
        XCTAssertGreaterThanOrEqual(h.display.debugHeldSendCountForTests, 1, "the card is still on its way")
        let message = h.injected.last { $0.contains("quick_result call_pret ") } ?? ""
        XCTAssertTrue(message.contains(QuickMessage.pendingCardLine("£3.95 · Pret flat white")), message)
        XCTAssertFalse(message.contains(CardFallback.noCardLine), "never asked for a card: \(message)")
        h.display.debugAnswerHeldSendsForTests(ok: true)
        await h.wait { !self.delivered(h, "call_pret").isEmpty }
        XCTAssertEqual(delivered(h, "call_pret").last?.data["parallel"], .bool(true), "personal quiet's path")
        XCTAssertEqual(delivered(h, "call_pret").last?.data["card"], .bool(true), "the card is up")
        XCTAssertEqual(h.creates.count - createsBefore, 1, "one create")
    }

    /// Fix-up (the skeptic, finding 5): an answer whose number has no words on either side that make a label ("It's £3.95.")
    /// gets the lookup's own label on its card ("Pret prices", the tool's label), never joined words or no card.
    func testAFallbackCardWithNoWordsForItsLabelTakesTheLookupsLabel() async {
        let h = await harness(pret: SearchLensBodies.pretItsPrice)
        defer { h.cleanUp() }
        await askPret(h)
        graceOver(h)
        await land(h, "Pret", call: "call_pret")
        await h.wait { !self.resultCreates(h).isEmpty && !self.delivered(h, "call_pret").isEmpty }
        let message = h.injected.last { $0.contains("quick_result call_pret ") } ?? ""
        XCTAssertTrue(message.contains(QuickMessage.pendingCardLine("£3.95 · Pret prices")), message)
        XCTAssertEqual(delivered(h, "call_pret").last?.data["card"], .bool(true), "the phone's card is up")
    }

    /// A result whose number no card rule takes ("from £3.50"): no card of the phone's, so the model is asked for one,
    /// now with its words first and the card in the same response; a reply that does so (its words, then show_card) needs
    /// no second create. Before, the line asked only for the card, and S1031's reply was the card alone.
    func testAResultWithNoCardOfItsOwnAsksForTheWordsFirstAndTheCardInTheSameResponse() async {
        let h = await harness(pret: SearchLensBodies.pretFrom)
        defer { h.cleanUp() }
        await askPret(h)
        graceOver(h)
        let createsBefore = h.creates.count
        await land(h, "Pret", call: "call_pret")
        await h.wait { !self.resultCreates(h).isEmpty }
        let message = h.injected.last { $0.contains("quick_result call_pret ") } ?? ""
        XCTAssertTrue(message.contains("No card is on the lens for it.\n" + CardFallback.noCardLine), message)
        XCTAssertTrue(message.contains("Say the answer first"), "its words first: \(message)")
        XCTAssertTrue(message.contains("in the same response"), message)
        // The model does so: its words, then its card, in the one response.
        h.server(.responseCreated(responseId: "resp_r1"))
        audible(h, "resp_r1", says: "A Pret flat white is from three fifty.")
        let card = RealtimeFunctionCall(callId: "call_card", name: "show_card",
                                        arguments: #"{"kind":"fact","title":"from £3.50","label":"Pret flat white","source_ids":["s1"]}"#,
                                        itemId: nil, responseId: "resp_r1")
        h.server(.functionCallArgumentsDone(card))
        h.server(.responseDone(responseId: "resp_r1", status: "completed", functionCalls: [card]))
        playedOut(h, "resp_r1")
        await h.wait(seconds: 1.5) { false }
        XCTAssertEqual(h.creates.count - createsBefore, 1, "one create: its words and its card came in one response")
        XCTAssertTrue(h.records("card_only_response").isEmpty, "never a card-only reply")
    }

    // MARK: Fix-up (the skeptic, finding 1): a lookup he cancels while its answer waits leaves nothing "ready"

    /// Whether `call` was cancelled (`quick_cancel`).
    private func cancelled(_ h: R2BHarness, _ call: String) -> Bool {
        h.records("quick_cancel").contains { $0.data["call_id"] == .string(call) }
    }

    /// His words "Cancel that." end his turn (the spoken command cancels the newest lookup, a comparison's options
    /// together); the server's reply to his turn is done.
    private func heSaysCancelThat(_ h: R2BHarness, item: String, calls: [String]) async {
        turnEnds(h, item, "Cancel that.", response: "resp_cancel")
        await h.wait(seconds: 1.5) { calls.allSatisfy { self.cancelled(h, $0) } }
        if !calls.allSatisfy({ cancelled(h, $0) }) { h.conversation.perform(voiceCommand: .cancelTool) }
        XCTAssertTrue(calls.allSatisfy { cancelled(h, $0) }, "setup: \(calls) cancelled")
        h.server(.responseDone(responseId: "resp_cancel", status: "completed", functionCalls: []))
    }

    /// He asks for the Costa price too (its own turn and lookup, "Costa prices"), held at the route.
    private func askCosta(_ h: R2BHarness) async {
        route.answer("Costa", with: SearchLensBodies.costa)
        turn(h, "item_costa", "And how much is one at Costa?", response: "resp_costa")
        reply(h, "resp_costa", said: "Checking.", calls: [search("call_costa", "Costa flat white price", label: "Costa prices",
                                                                  in: "resp_costa")])
        await h.wait { self.route.heldCount == 2 }
        XCTAssertEqual(route.heldCount, 2, "setup: both searches are out")
    }

    /// The answer lands while he talks ("Result ready · Pret prices" on the phone), then his words are "Cancel that.": the
    /// lookup is cancelled, so nothing may still say a result is ready: no Result ready, no phone notice, no ready line.
    /// Before (since 15894ca set Result ready as the answer landed), it stayed until another result was said, the
    /// session reset or he dismissed the phone's notice: a "ready" with nothing behind it.
    func testHeCancelsALookupWhoseAnswerWaitsAndNothingSaysItIsReady() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        await bannerUp(h)
        h.server(.speechStarted(itemId: "item_more", audioStartMs: nil))
        await land(h, "Pret", call: "call_pret")
        await h.wait(seconds: 1.5) { h.conversation.resultReadyTopic != nil }
        XCTAssertEqual(h.conversation.resultReadyTopic, "Pret prices", "setup: Result ready while he talks")
        XCTAssertEqual(h.conversation.notice?.id, "result_ready", "setup: the phone's Result ready notice")
        await heSaysCancelThat(h, item: "item_more", calls: ["call_pret"])
        graceOver(h)
        await h.wait(seconds: 1.5) { false }
        XCTAssertTrue(delivered(h, "call_pret").isEmpty, "never said")
        XCTAssertNil(h.conversation.resultReadyTopic, "no Result ready for a lookup he cancelled")
        XCTAssertNotEqual(h.conversation.notice?.id, "result_ready", "the phone's Result ready notice goes too")
        XCTAssertEqual(h.records("task_board").last?.data["ready"], .int(0), "no line says ready")
    }

    /// The same, then he pauses the mic: the paused lens says "Paused · place kept", never that a result is ready.
    func testAfterHeCancelsAWaitingAnswerThePausedLensSaysNothingIsReady() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        await bannerUp(h)
        h.server(.speechStarted(itemId: "item_more", audioStartMs: nil))
        await land(h, "Pret", call: "call_pret")
        await h.wait(seconds: 1.5) { h.conversation.resultReadyTopic != nil }
        XCTAssertEqual(h.conversation.resultReadyTopic, "Pret prices", "setup: Result ready while he talks")
        await heSaysCancelThat(h, item: "item_more", calls: ["call_pret"])
        graceOver(h)
        await h.wait(seconds: 0.8) { false }
        h.conversation.handle(lensAction: .pause, frameId: h.display.currentFrame?.id ?? "", source: .lens)
        let paused = LensFrames.pausedNote.text
        await h.wait(seconds: 2) {
            let note = h.display.currentFrame?.note?.text ?? ""
            return note == paused || note.contains("Result ready")
        }
        XCTAssertEqual(h.display.currentFrame?.note?.text, paused,
                       "the paused lens: \(String(describing: h.display.currentFrame?.id)) "
                       + "\(String(describing: h.display.currentFrame?.note?.text))")
    }

    /// A comparison whose options are both in while he talks shows Result ready; "Cancel that." cancels its options
    /// together, and nothing says a result is ready.
    func testCancellingAComparisonWhoseAnswersWaitLeavesNoResultReady() async {
        let h = await harness()
        defer { h.cleanUp() }
        route.answer("Costa", with: SearchLensBodies.costa)
        turn(h, "item_cmp", "Aster, is a flat white cheaper at Pret or at Costa?", response: "resp_cmp")
        reply(h, "resp_cmp", said: "Checking both.",
              calls: [search("call_p", "Pret flat white price", label: "Pret", in: "resp_cmp"),
                      search("call_c", "Costa flat white price", label: "Costa", in: "resp_cmp")])
        await h.wait { self.route.heldCount == 2 }
        XCTAssertEqual(route.heldCount, 2, "setup: both searches are out")
        await bannerUp(h)
        h.server(.speechStarted(itemId: "item_more", audioStartMs: nil))
        await land(h, "Pret", call: "call_p")
        await land(h, "Costa", call: "call_c")
        await h.wait(seconds: 1.5) { h.conversation.resultReadyTopic != nil }
        XCTAssertEqual(h.conversation.resultReadyTopic, "Pret", "setup: Result ready for the comparison")
        await heSaysCancelThat(h, item: "item_more", calls: ["call_p", "call_c"])
        graceOver(h)
        await h.wait(seconds: 1.5) { false }
        XCTAssertTrue(h.records("quick_delivered").isEmpty, "never said")
        XCTAssertNil(h.conversation.resultReadyTopic, "no Result ready for the comparison he cancelled")
        XCTAssertNotEqual(h.conversation.notice?.id, "result_ready")
        XCTAssertEqual(h.records("task_board").last?.data["ready"], .int(0))
    }

    /// Two lookups land while he talks: Result ready names the first in. He cancels that one on its phone row: Result ready
    /// names the other, still waiting (never nothing, never the cancelled one); he cancels the other: nothing is ready.
    func testCancellingOneOfTwoWaitingAnswersKeepsTheOthersLabel() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        await askCosta(h)
        h.server(.speechStarted(itemId: "item_more", audioStartMs: nil))
        await land(h, "Pret", call: "call_pret")
        await land(h, "Costa", call: "call_costa")
        await h.wait(seconds: 1.5) { h.tools.board.task(id: "call_costa")?.state == .done }
        XCTAssertEqual(h.conversation.resultReadyTopic, "Pret prices", "setup: the first one in")
        h.conversation.cancelTask(id: "call_pret")
        XCTAssertTrue(cancelled(h, "call_pret"), "setup: cancelled on its phone row")
        XCTAssertEqual(h.conversation.resultReadyTopic, "Costa prices", "the other answer still waits")
        XCTAssertEqual(h.conversation.notice?.phoneText, "Result ready · Costa prices")
        h.conversation.cancelTask(id: "call_costa")
        XCTAssertNil(h.conversation.resultReadyTopic, "nothing is waiting")
        XCTAssertNotEqual(h.conversation.notice?.id, "result_ready")
    }

    /// The same when he opens the first on its phone row (its card goes up, it is never said): Result ready names the
    /// other, which is then said at the next free floor.
    func testOpeningOneOfTwoWaitingAnswersKeepsTheOthersLabel() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        await askCosta(h)
        h.server(.speechStarted(itemId: "item_more", audioStartMs: nil))
        await land(h, "Pret", call: "call_pret")
        await land(h, "Costa", call: "call_costa")
        await h.wait(seconds: 1.5) { h.tools.board.task(id: "call_costa")?.state == .done }
        XCTAssertEqual(h.conversation.resultReadyTopic, "Pret prices", "setup: the first one in")
        h.conversation.openTask(id: "call_pret")
        await h.wait(seconds: 1.5) { !h.records("quick_given").isEmpty }
        XCTAssertFalse(h.records("quick_given").isEmpty, "setup: opened, so it is his now")
        XCTAssertEqual(h.conversation.resultReadyTopic, "Costa prices", "the other answer still waits")
        turnEnds(h, "item_more", "Thanks.", response: "resp_more")
        reply(h, "resp_more", said: "Sure.")
        graceOver(h)
        await h.wait { !self.delivered(h, "call_costa").isEmpty }
        XCTAssertTrue(delivered(h, "call_pret").isEmpty, "the opened one is never said")
        XCTAssertNil(h.conversation.resultReadyTopic, "said: nothing is waiting")
    }

    // MARK: Fix-up (the skeptic, finding 1): Result ready never takes another phone notice's place

    /// Another phone notice is up (Aster's question about which note to forget) when an answer lands while he talks:
    /// Result ready is set (the phone derives its own "Result ready · <label>" banner from it) but never takes that
    /// notice's slot, and once the answer is said the question is still up. Before (since 15894ca set Result ready as the
    /// answer lands, and cleared its notice once said), the question was replaced, then cleared: gone for good.
    func testAWaitingAnswerNeverWipesAnotherPhoneNotice() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        await bannerUp(h)
        h.conversation.notice = PhoneNotice(id: "forget_ambiguous", channel: .info,
                                            phoneText: "Which note should Aster forget? Gym times · Dentist", spoken: nil)
        h.server(.speechStarted(itemId: "item_more", audioStartMs: nil))
        await land(h, "Pret", call: "call_pret")
        await h.wait(seconds: 1.5) { h.conversation.resultReadyTopic != nil }
        XCTAssertEqual(h.conversation.resultReadyTopic, "Pret prices", "setup: Result ready while he talks")
        XCTAssertEqual(h.conversation.notice?.id, "forget_ambiguous", "the question keeps its slot")
        turnEnds(h, "item_more", "And a croissant too?", response: "resp_more")
        reply(h, "resp_more", said: "Sure.")
        graceOver(h)
        await h.wait { !self.delivered(h, "call_pret").isEmpty }
        await h.wait(seconds: 0.5) { false }
        XCTAssertNil(h.conversation.resultReadyTopic, "setup: said")
        XCTAssertEqual(h.conversation.notice?.id, "forget_ambiguous", "the question is still up once the answer is said")
    }

    // MARK: Fix-up (the skeptic's nit, finding 1): his speech grace alone never ends a banner "ready"

    /// The answer lands just after he stopped talking, with nothing answering him (the phone cancelled the reply: side talk,
    /// a bare name): only his 0.6 s speech grace holds it, so it is said as the grace ends and its card replaces the banner
    /// in one send, its line done with its card (TASKS §2.4 rule 5). Before, the grace counted as a busy floor: the banner
    /// ended "ready" with a ✓ frame and the card followed about 0.4 s later in a second send.
    func testAnAnswerThatLandsInHisSpeechGraceReplacesItsBannerInOneSend() async {
        let h = await harness()
        defer { h.cleanUp() }
        await askPret(h)
        await bannerUp(h)
        h.conversation.turnSpeechEndedAt = h.conversation.now
        await land(h, "Pret", call: "call_pret")
        XCTAssertTrue(h.conversation.now - (h.conversation.turnSpeechEndedAt ?? 0) < ResultFloor.speechGrace,
                      "setup: it landed inside his speech grace")
        XCTAssertEqual(h.tools.board.task(id: "call_pret")?.isRunning, true, "no ✓ before its card")
        XCTAssertNil(bannerEnd(h, "call_pret"), "the banner waits for its card")
        await h.wait { !self.delivered(h, "call_pret").isEmpty && self.bannerEnd(h, "call_pret") != nil }
        XCTAssertEqual(bannerEnd(h, "call_pret"), "card", "the card took the banner's place in one send")
        XCTAssertEqual(delivered(h, "call_pret").last?.data["card"], .bool(true))
    }

    // MARK: Fix-up (the skeptic's nit, finding 4): a private result with nothing shown is never said to be on the lens

    /// He asks privately, then talks about something else; the answer lands. Returns its result's message to the model.
    private func privateAskLands(_ h: R2BHarness) async -> String {
        turn(h, "item_priv", "Privately, how much is a flat white at the Quay Street cafe?", response: "resp_priv")
        reply(h, "resp_priv", said: "Checking.", calls: [search("call_priv", "Quay Street cafe flat white price",
                                                                label: "Cafe prices", in: "resp_priv")])
        await h.wait { self.route.heldCount == 1 }
        XCTAssertEqual(route.heldCount, 1, "setup: the private search is out")
        turn(h, "item_side", "What's the weather like in Leeds today?", response: "resp_side")
        reply(h, "resp_side", said: "Dry and about fourteen degrees.")
        await land(h, "Quay", call: "call_priv")
        graceOver(h)
        await h.wait { !self.delivered(h, "call_priv").isEmpty }
        XCTAssertEqual(delivered(h, "call_priv").last?.data["private"], .bool(true), "setup: a private ask, without a word")
        return h.injected.last { $0.contains("quick_result call_priv ") } ?? ""
    }

    /// An unsure private answer with nothing for a card: no card, and its line is given (finding 4), so nothing of it is on
    /// the lens or the panel: the model is told so, never that it is on the lens or the task panel (it might tell him to
    /// look at his panel). Before, the line said "it is on the lens or the task panel" whatever was shown.
    func testAPrivateAnswerWithNothingShownIsNeverSaidToBeOnTheLensOrPanel() async {
        let h = await harness()
        defer { h.cleanUp() }
        route.answer("Quay", with: SearchLensBodies.quayUnsure)
        let message = await privateAskLands(h)
        XCTAssertEqual(delivered(h, "call_priv").last?.data["card"], .bool(false), "setup: nothing for a card")
        XCTAssertTrue(message.contains(QuickMessage.privateSinceUnshownLine), message)
        XCTAssertFalse(message.contains(QuickMessage.privateSinceLine), message)
        XCTAssertTrue(resultCreates(h).isEmpty, "nothing said")
    }

    /// The boundary (a pin): a private answer whose card went up silently is still on the lens, and its line says so.
    func testAPrivateAnswerWhoseCardWentUpIsSaidToBeOnTheLens() async {
        let h = await harness()
        defer { h.cleanUp() }
        route.answer("Quay", with: SearchLensBodies.quaySure)
        let message = await privateAskLands(h)
        XCTAssertEqual(delivered(h, "call_priv").last?.data["card"], .bool(true), "setup: its card went up")
        XCTAssertTrue(message.contains(QuickMessage.privateSinceLine), message)
        XCTAssertTrue(resultCreates(h).isEmpty, "nothing said")
    }

    /// A private comparison he has said other things since goes without a word: no compare card goes up and its lines
    /// leave the panel, so each option's message tells the model nothing of it is shown, never that it is on the lens or
    /// the task panel. Before, every option's message said "it is on the lens or the task panel".
    func testAPrivateComparisonIsNeverSaidToBeOnTheLensOrPanel() async {
        let h = await harness(pret: SearchLensBodies.pretFacts)
        defer { h.cleanUp() }
        route.answer("Costa", with: SearchLensBodies.costaFacts)
        turn(h, "item_cmp", "Privately, is a flat white cheaper at Pret or at Costa?", response: "resp_cmp")
        reply(h, "resp_cmp", said: "Checking both.",
              calls: [search("call_p", "Pret flat white price", label: "Pret", in: "resp_cmp"),
                      search("call_c", "Costa flat white price", label: "Costa", in: "resp_cmp")])
        await h.wait { self.route.heldCount == 2 }
        XCTAssertEqual(route.heldCount, 2, "setup: both searches are out")
        turn(h, "item_side", "What's the weather like in Leeds today?", response: "resp_side")
        reply(h, "resp_side", said: "Dry and about fourteen degrees.")
        await land(h, "Pret", call: "call_p")
        await land(h, "Costa", call: "call_c")
        graceOver(h)
        await h.wait { !self.delivered(h, "call_p").isEmpty }
        XCTAssertEqual(delivered(h, "call_p").last?.data["private"], .bool(true), "setup: a private ask, without a word")
        XCTAssertTrue(h.records("quick_group_card").isEmpty, "setup: no compare card")
        let members = h.injected.filter { $0.contains("quick_result call_p ") || $0.contains("quick_result call_c ") }
        XCTAssertEqual(members.count, 2)
        for message in members {
            XCTAssertTrue(message.contains(QuickMessage.privateSinceUnshownLine), message)
            XCTAssertFalse(message.contains(QuickMessage.privateSinceLine), message)
        }
        XCTAssertTrue(resultCreates(h).isEmpty, "nothing said")
    }

    // MARK: Fix-up (the skeptic's nit, finding 3): a compare card that fails to send still gets a card asked for

    /// The phone's compare card fails to send (the glasses' display timeout): the model is asked once, before the reply's
    /// create, to put a card up itself, and never told a compare card is on the lens. Before, the options' no-card line
    /// was dropped for the phone's card and nothing asked the model for one, so the lens kept no values.
    func testAComparisonWhoseCardFailsToSendAsksTheModelForACardOnce() async {
        let h = await harness(pret: SearchLensBodies.pretFacts)
        defer { h.cleanUp() }
        route.answer("Costa", with: SearchLensBodies.costaFacts)
        turn(h, "item_cmp", "Aster, is a flat white cheaper at Pret or at Costa?", response: "resp_cmp")
        reply(h, "resp_cmp", said: "Checking both.",
              calls: [search("call_p", "Pret flat white price", label: "Pret", in: "resp_cmp"),
                      search("call_c", "Costa flat white price", label: "Costa", in: "resp_cmp")])
        await h.wait { self.route.heldCount == 2 }
        XCTAssertEqual(route.heldCount, 2, "setup: both searches are out")
        graceOver(h)
        h.display.debugHoldCardSendsForTests = true
        await land(h, "Pret", call: "call_p")
        await land(h, "Costa", call: "call_c")
        await h.wait { h.display.debugHeldSendCountForTests >= 1 }
        XCTAssertGreaterThanOrEqual(h.display.debugHeldSendCountForTests, 1, "setup: the compare card's send is held")
        h.display.debugAnswerHeldSendsForTests(ok: false)
        await h.wait { !h.records("quick_group_card").isEmpty && !self.resultCreates(h).isEmpty }
        XCTAssertEqual(h.records("quick_group_card").last?.data["sent"], .bool(false), "setup: the card's send failed")
        XCTAssertEqual(h.injected.filter { $0 == CardFallback.noCardLine || $0.contains(CardFallback.noCardLine) }.count, 1,
                       "the model is asked for a card once: \(h.injected.suffix(4))")
        XCTAssertFalse(h.injected.contains { $0.contains("a compare card is already on the lens") }, "never told it is up")
        XCTAssertEqual(resultCreates(h).count, 1, "one reply for the comparison")
    }
}
