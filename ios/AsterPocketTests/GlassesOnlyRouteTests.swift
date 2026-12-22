// Glasses-only route policy (BIG_ROUND_PLAN D3, requirement 2). Owner: G.

import XCTest

final class GlassesOnlyRouteTests: XCTestCase {
    private let configs = ["C1", "C2", "C4", "C5", "", "c1", "C3", "phone"]
    private let codes = ["no_glasses_mic", "route_not_verified", "background_activation", "audio_session", "mic_permission", ""]

    /// Exhaustive sweep: no input to any function ever yields "C4".
    func testNoInputEverYieldsThePhoneMic() {
        for mic in ["glasses", "phone", "earbuds", "", "unknown"] {
            XCTAssertNotEqual(GlassesOnlyRoute.config(forPreferredMic: mic), "C4", mic)
        }
        for c in configs {
            for h0 in [false, true] {
                let effective = GlassesOnlyRoute.effective(configured: c, h0Refuted: h0)
                XCTAssertNotEqual(effective, "C4", "\(c) h0=\(h0)")
                XCTAssertTrue(GlassesOnlyRoute.isConversationRoute(effective), "\(c) h0=\(h0)")
            }
            for code in codes {
                for attached in [false, true] {
                    let fb = GlassesOnlyRoute.coldStartFallback(from: c, code: code, glassesSpeechAttached: attached)
                    XCTAssertNotEqual(fb, "C4")
                    if let fb { XCTAssertEqual(fb, "C2") }
                }
            }
            XCTAssertNil(GlassesOnlyRoute.fallbackNotice(to: "C4"))
        }
    }

    func testPreferredMicMapping() {
        XCTAssertEqual(GlassesOnlyRoute.config(forPreferredMic: "glasses"), "C1")
        XCTAssertEqual(GlassesOnlyRoute.config(forPreferredMic: "earbuds"), "C5")
        // A stored "phone" preference still decodes; it means the glasses now.
        XCTAssertEqual(GlassesOnlyRoute.config(forPreferredMic: "phone"), "C1")
    }

    func testEffectiveKeepsGlassesRoutesAndDropsC4() {
        XCTAssertEqual(GlassesOnlyRoute.effective(configured: "C1", h0Refuted: false), "C1")
        // H0 refuted: the lens yields to the call screen; never the phone mic.
        XCTAssertEqual(GlassesOnlyRoute.effective(configured: "C1", h0Refuted: true), "C1")
        XCTAssertEqual(GlassesOnlyRoute.effective(configured: "C2", h0Refuted: true), "C2")
        XCTAssertEqual(GlassesOnlyRoute.effective(configured: "C5", h0Refuted: true), "C5")
        XCTAssertEqual(GlassesOnlyRoute.effective(configured: "C4", h0Refuted: false), "C1")
        XCTAssertEqual(GlassesOnlyRoute.effective(configured: "C4", h0Refuted: true), "C1")
    }

    /// The pure half of R's start guard: `ConversationController.start` refuses C4 with
    /// `phone_mic_not_allowed`.
    func testC4IsNeverAConversationRoute() {
        XCTAssertFalse(GlassesOnlyRoute.isConversationRoute("C4"))
        XCTAssertFalse(GlassesOnlyRoute.isConversationRoute("unknown"))
        for c in ["C1", "C2", "C5"] { XCTAssertTrue(GlassesOnlyRoute.isConversationRoute(c), c) }
        XCTAssertEqual(GlassesOnlyRoute.refusalCode, "phone_mic_not_allowed")
    }

    func testColdStartFallbackIsC2OnlyWithGlassesSpeechAttached() {
        for code in ["no_glasses_mic", "route_not_verified"] {
            XCTAssertEqual(GlassesOnlyRoute.coldStartFallback(from: "C1", code: code, glassesSpeechAttached: true), "C2")
            XCTAssertNil(GlassesOnlyRoute.coldStartFallback(from: "C1", code: code, glassesSpeechAttached: false),
                         "without speech the start fails honestly")
        }
        XCTAssertNil(GlassesOnlyRoute.coldStartFallback(from: "C1", code: "mic_permission", glassesSpeechAttached: true))
        XCTAssertNil(GlassesOnlyRoute.coldStartFallback(from: "C2", code: "no_glasses_mic", glassesSpeechAttached: true))
        XCTAssertNil(GlassesOnlyRoute.coldStartFallback(from: "C5", code: "no_glasses_mic", glassesSpeechAttached: true))
    }

    /// `ConversationP3Tests`-style options switch: whatever the fallback picks must itself pass
    /// the start guard, so R's fallback never trips its own refusal.
    func testFallbackTargetPassesTheStartGuard() {
        for code in codes {
            if let target = GlassesOnlyRoute.coldStartFallback(from: "C1", code: code, glassesSpeechAttached: true) {
                XCTAssertTrue(GlassesOnlyRoute.isConversationRoute(target))
            }
        }
    }

    func testFallbackNoticeNamesTheGlassesNotThePhone() {
        let text = try? XCTUnwrap(GlassesOnlyRoute.fallbackNotice(to: "C2"))
        XCTAssertEqual(text, "Using the glasses' speech input. The glasses mic didn't connect.")
        XCTAssertFalse((text ?? "").lowercased().contains("phone"))
        XCTAssertNil(GlassesOnlyRoute.fallbackNotice(to: "C1"))
        XCTAssertNil(GlassesOnlyRoute.fallbackNotice(to: "C5"))
    }

    // MARK: Review fixes

    /// Built-in mic snapshot (the glasses HFP input dropped while paused), then Talk: the gate
    /// must stay closed on C1 / C5; C2 has no WebRTC mic.
    func testTalkNeverOpensTheMicOnALostGlassesRoute() {
        XCTAssertFalse(GlassesOnlyRoute.micMayOpen(config: "C1", routeHolds: false))
        XCTAssertFalse(GlassesOnlyRoute.micMayOpen(config: "C5", routeHolds: false))
        XCTAssertTrue(GlassesOnlyRoute.micMayOpen(config: "C1", routeHolds: true))
        XCTAssertTrue(GlassesOnlyRoute.micMayOpen(config: "C2", routeHolds: false))
        XCTAssertFalse(GlassesOnlyRoute.micMayOpen(config: "C4", routeHolds: true), "never the phone mic")
        XCTAssertFalse(GlassesOnlyRoute.micMayOpen(config: nil, routeHolds: true))
    }

    /// C1 never takes AirPods or a car as the conversation mic.
    func testC1PicksOnlyAGlassesNamedHFPPort() {
        XCTAssertEqual(GlassesOnlyRoute.pickHFPInput(["AirPods Pro", "Meta RB Display 0000"], wantGlasses: true), 1)
        XCTAssertNil(GlassesOnlyRoute.pickHFPInput(["AirPods Pro", "Car Audio"], wantGlasses: true))
        XCTAssertNil(GlassesOnlyRoute.pickHFPInput([], wantGlasses: true))
        XCTAssertEqual(GlassesOnlyRoute.pickHFPInput(["Meta RB Display 0000", "AirPods Pro"], wantGlasses: false), 1)
        XCTAssertTrue(GlassesOnlyRoute.looksLikeGlasses("Meta RB Display 0000"), "the glasses' port name")
    }
}
