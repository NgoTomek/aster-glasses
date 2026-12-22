// s1025 r2 (item 5, G1) through the REAL GlassesSession (hosted, Debug): the clean link return's glue. The review: no
// host test failed when the GlassesSession wiring of G1 was reverted. These drive GlassesSession's own HFP, link-back,
// create-decision and unrequested-stop code with its Debug-only seams (no DAT, no glasses: creates only record their
// trigger, device facts are synthetic, a clock offset moves the policy's seconds). Edge times from boot 89ce5b9e's probe
// log (seconds after the drop); no ids or words. Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class Quality25OctR2GlassesHostTests: XCTestCase {
    private var dir: URL!
    private var log: ProbeLog!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-glasses-\(UUID().uuidString)")
        log = ProbeLog(directory: dir)
        GlassesSession.debugClockOffsetForTests = 0
    }

    override func tearDown() async throws {
        GlassesSession.debugClockOffsetForTests = 0
        try? FileManager.default.removeItem(at: dir)
    }

    private func advance(_ seconds: Double) { GlassesSession.debugClockOffsetForTests += seconds }

    private func settle() async { try? await Task.sleep(nanoseconds: 150_000_000) }

    private func records(_ ev: String) -> [ProbeRecord] { log.tail(limit: 800).filter { $0.ev == ev } }

    /// 89ce5b9e up to the clean return: a session lived 61.5 s with the glasses' audio up; the device ended it with the
    /// link drop; HFP went down, came back 55 ms before the link 14.3 s later.
    private func cleanReturn(_ g: GlassesSession, causes: @escaping (LensLossCause?) -> Void) async {
        g.debugReadyForTests = true
        g.debugCreatesForTests = []
        g.onLensCause = causes
        g.conversationLive = { true }
        g.conversationStarted()
        _ = await g.requestCreate(.talk)
        XCTAssertEqual(g.debugCreatesForTests, [.talk])
        advance(3.5)
        g.hfpChanged(active: true)
        advance(58)
        g.debugLinkForTests(connected: false)
        g.debugUnrequestedStopForTests(link: "disconnected", hinge: "open", don: "donned")
        await settle()
        advance(0.37)
        g.hfpChanged(active: false)
        advance(13.85)
        g.hfpChanged(active: true)        // HFP back while the link is still down
        advance(0.055)
        g.debugLinkForTests(connected: true)
        await settle()                    // the link-back request runs
    }

    /// HFP up before the link is never "Lens paused after several drops"; the link's edge decides a clean return: the
    /// 3 s settle (logged clean_return), "Lens coming back" meanwhile, and the create when it is over.
    func testTheCleanReturnRunsThroughGlassesSession() async {
        let g = GlassesSession(log: log)
        var causes: [LensLossCause?] = []
        await cleanReturn(g) { causes.append($0) }
        XCTAssertFalse(causes.contains(.reconnectPaused), "never 'Lens paused after several drops' after one drop")
        XCTAssertEqual(records("dat_hfp_recovery").filter { $0.data["phase"]?.stringValue == "hfp_before_link" }.count, 1)
        let decision = records("dat_create_decision").last { $0.data["trigger"]?.stringValue == "linkBack" }?.data
        XCTAssertEqual(decision?["reason"]?.stringValue, "clean_return_settle")
        XCTAssertEqual(decision?["clean_return"], .bool(true))
        XCTAssertEqual(causes.last, .waitingForPause, "Lens coming back, while the settle runs")
        advance(3.1)
        _ = await g.requestCreate(.linkBack)
        XCTAssertEqual(g.debugCreatesForTests, [.talk, .linkBack], "created 3 s after the glasses were back")
        XCTAssertTrue(g.lifecycle.currentCleanReturn)
    }

    /// 89ce5b9e 11:59:08: 4 s after the clean return the glasses came off; the stop was classified `disconnected` with
    /// don `doffed`. The breaker treats it as the glasses coming off: the clean return stays on for the next drop.
    func testTheGlassesComingOffNeverTripTheBreaker() async {
        let g = GlassesSession(log: log)
        await cleanReturn(g) { _ in }
        advance(3.1)
        _ = await g.requestCreate(.linkBack)
        advance(4.05)
        g.debugLinkForTests(connected: false)
        g.debugUnrequestedStopForTests(link: "disconnected", hinge: "open", don: "doffed")
        XCTAssertEqual(records("dat_stop_classified").last?.data["kind"]?.stringValue, "disconnected")
        XCTAssertFalse(g.lifecycle.cleanReturnDisarmed)
        XCTAssertTrue(records("dat_hfp_recovery").filter { $0.data["phase"]?.stringValue == "clean_disarmed" }.isEmpty)
        // s1025 r3 (T1): put back on 21 s later. The take-off's drop is no flap: the glasses' return is a clean return
        // again (before: hfp_steady, two drops inside 60 s).
        await settle()                    // the stop's own request runs (the link is down)
        g.hfpChanged(active: false)
        advance(21)
        g.hfpChanged(active: true)        // HFP back while the link is still down
        g.debugLinkForTests(connected: true)
        await settle()                    // the link-back request runs
        let decision = records("dat_create_decision").last { $0.data["trigger"]?.stringValue == "linkBack" }?.data
        XCTAssertEqual(decision?["reason"]?.stringValue, "clean_return_settle")
        XCTAssertEqual(decision?["clean_return"], .bool(true))
        // The take-off's end left the HFP recovery's back-off as it was: the create comes when the settle ends.
        advance(3.1)
        _ = await g.requestCreate(.linkBack)
        XCTAssertEqual(g.debugCreatesForTests, [.talk, .linkBack, .linkBack], "created 3 s after the glasses were back on")
    }

    /// s1025 r3 (T1): 25 Oct's order through GlassesSession: the don read doffed 0.6 s before the take-off's drop, so the
    /// drop is a take-off from its edge; on the put-back the link's edge is refused (the don still reads doffed) and the
    /// don's edge asks that trigger again: a clean return, created when the settle ends.
    func testTheDonReadBeforeTheDropAndItsEdgeAsksAgainOnThePutBack() async {
        let g = GlassesSession(log: log)
        await cleanReturn(g) { _ in }
        advance(3.1)
        _ = await g.requestCreate(.linkBack)
        advance(3.45)
        g.debugWearForTests(don: "doffed")
        advance(0.6)
        g.debugLinkForTests(connected: false)
        XCTAssertEqual(g.lifecycle.drops.last?.doffedAtEdge, true, "a take-off from its edge")
        g.debugUnrequestedStopForTests(link: "disconnected", hinge: "open", don: "doffed")
        XCTAssertFalse(g.lifecycle.cleanReturnDisarmed)
        await settle()                    // the stop's own request runs (the link is down)
        g.hfpChanged(active: false)
        advance(21)
        g.hfpChanged(active: true)        // HFP back while the link is still down
        advance(0.05)
        g.debugLinkForTests(connected: true)
        await settle()                    // the link-back request runs: the don still reads doffed
        XCTAssertEqual(records("dat_create_decision").last { $0.data["trigger"]?.stringValue == "linkBack" }?
                        .data["reason"]?.stringValue, "doffed")
        advance(0.03)
        g.debugWearForTests(don: "donned")
        await settle()                    // the don's edge asks the waiting link-back again
        let decision = records("dat_create_decision").last { $0.data["trigger"]?.stringValue == "linkBack" }?.data
        XCTAssertEqual(decision?["reason"]?.stringValue, "clean_return_settle")
        XCTAssertEqual(decision?["clean_return"], .bool(true))
        advance(3.1)
        _ = await g.requestCreate(.linkBack)
        XCTAssertEqual(g.debugCreatesForTests, [.talk, .linkBack, .linkBack], "created 3 s after the glasses were back on")
    }

    /// The same young drop with the glasses still on is a failed return: one strike turns the clean return off.
    func testAYoungDropWithTheGlassesOnTripsTheBreaker() async {
        let g = GlassesSession(log: log)
        await cleanReturn(g) { _ in }
        advance(3.1)
        _ = await g.requestCreate(.linkBack)
        advance(4.05)
        g.debugLinkForTests(connected: false)
        g.debugUnrequestedStopForTests(link: "disconnected", hinge: "open", don: "donned")
        XCTAssertTrue(g.lifecycle.cleanReturnDisarmed)
        XCTAssertEqual(records("dat_hfp_recovery").last { $0.data["phase"]?.stringValue == "clean_disarmed" }?
                        .data["why"]?.stringValue, "ended_young")
    }

    /// s1025 r3 (T1): K5's hold log counts the drops that started the hold. A take-off's drop in the same minute (the don
    /// read doffed at it) is logged apart, never among them.
    func testTheFlappingLogCountsOnlyTheDropsThatStartedTheHold() async {
        let g = GlassesSession(log: log)
        g.debugReadyForTests = true
        g.debugCreatesForTests = []
        g.autoRestart = false             // no create asks: only the link's own bookkeeping
        g.conversationLive = { true }
        g.debugWearForTests(don: "doffed")
        g.debugLinkForTests(connected: false)   // taken off
        advance(5)
        g.debugLinkForTests(connected: true)
        g.debugWearForTests(don: "donned")
        for _ in 0..<3 {                         // three drops with the glasses on
            advance(5)
            g.debugLinkForTests(connected: false)
            advance(5)
            g.debugLinkForTests(connected: true)
        }
        await settle()
        let holds = records("dat_flapping").filter { $0.data["phase"] == nil }
        XCTAssertEqual(holds.count, 1, "one hold")
        XCTAssertEqual(holds.first?.data["drops"], .int(3), "the drops that started it")
        XCTAssertEqual(holds.first?.data["take_off_drops"], .int(1))
    }
}
