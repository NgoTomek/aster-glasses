// STABILITY_SPEC §6.2 and §9 "LensMetricsAccumulatorTests" (package L).

import XCTest

final class LensMetricsAccumulatorTests: XCTestCase {
    private func f(_ id: String, _ word: StateWord?, content: Bool = false) -> LensMetricsFrame {
        LensMetricsFrame(id: id, word: word, hasContent: content)
    }

    func testCountsPerWhy() {
        var m = LensMetricsAccumulator()
        m.start(at: 0)
        m.noteSend(f("state:listening", .listening), why: "mic", at: 1, replacedOnScreenMs: nil)
        m.noteSend(f("state:hearing", .hearing), why: "cosmetic", at: 2, replacedOnScreenMs: 1000)
        m.noteSend(f("c_1", .listening, content: true), why: "content", at: 3, replacedOnScreenMs: 1000)
        m.noteSend(f("c_1", .speaking, content: true), why: "stop_entry", at: 4, replacedOnScreenMs: 1000)
        m.noteSend(f("c_1", .listening, content: true), why: "rail", at: 6, replacedOnScreenMs: 2000)
        m.noteSend(f("c_1", .listening, content: true), why: "resend", at: 7, replacedOnScreenMs: 1000)
        let w = m.closeWindow(at: 60)
        XCTAssertEqual(w.sends, 6)
        XCTAssertEqual(w.micSends, 1)
        XCTAssertEqual(w.cosmeticSends, 1)
        XCTAssertEqual(w.contentSends, 1)
        XCTAssertEqual(w.stopEntrySends, 1)
        XCTAssertEqual(w.railSends, 1)
        XCTAssertEqual(w.resendSends, 1)
        XCTAssertEqual(w.cardsShown, 1, "one card, however often its rail changed")
        XCTAssertEqual(w.sendsPerMin, 6, accuracy: 0.01)
    }

    func testMinOnScreenExcludesMicAndStopEntryReplacements() {
        var m = LensMetricsAccumulator()
        m.start(at: 0)
        m.noteSend(f("state:listening", .listening), why: "mic", at: 0, replacedOnScreenMs: nil)
        m.noteSend(f("state:thinking", .thinking), why: "cosmetic", at: 1, replacedOnScreenMs: 1000)
        m.noteSend(f("state:speaking", .speaking), why: "stop_entry", at: 1.3, replacedOnScreenMs: 300)
        m.noteSend(f("state:listening", .listening), why: "rail", at: 3, replacedOnScreenMs: 1700)
        m.noteSend(f("state:micOff", .micOff), why: "mic", at: 3.2, replacedOnScreenMs: 200)
        let w = m.closeWindow(at: 10)
        XCTAssertEqual(w.minOnScreenMs, 1000)
        XCTAssertEqual(w.minOnScreenMsAll, 200)
        XCTAssertEqual(w.shortFrames, 0, "short frames replaced by mic / stop entry are allowed")
    }

    func testShortFrameCounted() {
        var m = LensMetricsAccumulator()
        m.start(at: 0)
        m.noteSend(f("state:listening", .listening), why: "mic", at: 0, replacedOnScreenMs: nil)
        m.noteSend(f("state:thinking", .thinking), why: "cosmetic", at: 0.6, replacedOnScreenMs: 600)
        XCTAssertEqual(m.closeWindow(at: 1).shortFrames, 1)
    }

    func testSpeakingFlapDetection() {
        var m = LensMetricsAccumulator()
        m.start(at: 100)
        m.noteSend(f("state:speaking", .speaking), why: "stop_entry", at: 103.2, replacedOnScreenMs: nil)
        m.noteSend(f("state:listening", .listening), why: "rail", at: 105.2, replacedOnScreenMs: 2000)
        m.noteSend(f("state:speaking", .speaking), why: "stop_entry", at: 105.8, replacedOnScreenMs: 600)
        XCTAssertEqual(m.closeWindow(at: 110).speakingFlaps, 1, "run 3 t = 104")
        // A real pause (> 2 s) between answers is not a flap.
        m.noteSend(f("state:listening", .listening), why: "rail", at: 111, replacedOnScreenMs: 5000)
        m.noteSend(f("state:speaking", .speaking), why: "stop_entry", at: 114, replacedOnScreenMs: 3000)
        XCTAssertEqual(m.closeWindow(at: 115).speakingFlaps, 0)
    }

    func testBannerGapDetection() {
        var m = LensMetricsAccumulator()
        m.start(at: 50)
        m.noteSend(f(LensFrames.workingCardId, .working, content: true), why: "content", at: 55.8, replacedOnScreenMs: nil)
        m.noteSend(f("state:listening", .listening), why: "mic", at: 59.4, replacedOnScreenMs: 3600)
        m.noteSend(f("a_1", .listening, content: true), why: "content", at: 60.1, replacedOnScreenMs: 700)
        XCTAssertEqual(m.closeWindow(at: 61).bannerGaps, 1, "run 3 L203")
        var direct = LensMetricsAccumulator()
        direct.start(at: 50)
        direct.noteSend(f(LensFrames.workingCardId, .working, content: true), why: "content", at: 55.8, replacedOnScreenMs: nil)
        direct.noteSend(f("a_1", .speaking, content: true), why: "content", at: 59.3, replacedOnScreenMs: 3500)
        XCTAssertEqual(direct.closeWindow(at: 61).bannerGaps, 0, "the card replaces the banner in one send")
    }

    func testWindowResetAndCumulativeLine() {
        var m = LensMetricsAccumulator()
        m.start(at: 0)
        m.noteSend(f("state:listening", .listening), why: "mic", at: 1, replacedOnScreenMs: nil)
        m.noteSkip("identical_onscreen")
        m.noteSkip("cosmetic_short")
        m.noteSkip("coalesced")
        m.noteBridge()
        m.noteFallback()
        m.noteMissing()
        m.noteCut(2)
        XCTAssertFalse(m.windowDue(at: 30))
        XCTAssertTrue(m.windowDue(at: 60))
        let w1 = m.closeWindow(at: 60)
        XCTAssertEqual(w1.windowS, 60)
        XCTAssertEqual(w1.skippedIdentical, 1)
        XCTAssertEqual(w1.skippedCosmeticShort, 1)
        XCTAssertEqual(w1.coalesced, 1)
        XCTAssertEqual(w1.speakingBridges, 1)
        XCTAssertEqual(w1.cardFallbacks, 1)
        XCTAssertEqual(w1.cardsMissing, 1)
        XCTAssertEqual(w1.textCuts, 2)
        m.noteSend(f("state:micOff", .micOff), why: "mic", at: 70, replacedOnScreenMs: 69000)
        let w2 = m.closeWindow(at: 120)
        XCTAssertEqual(w2.sends, 1)
        XCTAssertEqual(w2.skippedIdentical, 0, "window counters reset")
        let total = m.cumulative(at: 120)
        XCTAssertEqual(total.sends, 2)
        XCTAssertEqual(total.windowS, 120)
        XCTAssertEqual(total.fields(cumulative: true).first { $0.0 == "cumulative" }?.1, 1)
    }
}
