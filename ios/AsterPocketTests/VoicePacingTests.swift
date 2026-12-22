// VoicePacing, ServerTiming, VoiceStartCopy (docs/lens-fix/FIX_PLAN.md §5.5 items 7-9 with
// BIG_ROUND_PLAN D1 / D2). Owner: R. Pure logic only.

import XCTest

final class VoicePacingTests: XCTestCase {
    // 7. Success sets the interval; a failure does not (D2 supersedes FIX_PLAN's 5 s floor).
    func testSuccessSetsIntervalFailureDoesNot() {
        var p = VoicePacing()
        p.noteSuccess(at: 0)
        XCTAssertEqual(p.remaining(at: 10), 10 + VoicePacing.margin, accuracy: 1e-9)
        XCTAssertEqual(p.remaining(at: 22), 0)
        var f = VoicePacing()
        f.noteFailure(code: "upstream_slow", status: 504, at: 0)
        XCTAssertEqual(f.remaining(at: 0.1), 0, "a failed attempt never blocks the next one")
        f.noteFailure(code: "internal_error", status: 502, at: 1)
        XCTAssertEqual(f.remaining(at: 1.1), 0)
    }

    func testTheLargerWaitWins() {
        var p = VoicePacing()
        p.noteSuccess(at: 0)
        p.noteFailure(code: "upstream_slow", status: 504, at: 5)
        XCTAssertEqual(p.remaining(at: 6), 14 + VoicePacing.margin, accuracy: 1e-9)
    }

    func testVoiceTooSoonWaitsAFullIntervalOnce() {
        var p = VoicePacing()
        p.noteFailure(code: "voice_too_soon", status: 429, at: 100)
        XCTAssertEqual(p.remaining(at: 100), VoicePacing.successInterval + VoicePacing.margin, accuracy: 1e-9)
        p.noteFailure(code: "voice_too_soon", status: 429, at: 110)
        XCTAssertEqual(p.remaining(at: 110), 11.5, accuracy: 1e-9, "not extended while one is running")
    }

    func testRefusalsBeforeAcceptDoNotPace() {
        var p = VoicePacing()
        p.noteFailure(code: "assistant_pair_required", status: 403, at: 0)
        XCTAssertEqual(p.remaining(at: 0), 0)
        XCTAssertTrue(VoicePacing.refusedBeforeAccept(code: "invalid_request", status: 400))
    }

    // 8. One automatic retry per Talk; a Pause cancels it.
    func testOneRetryPerTalk() {
        XCTAssertTrue(VoicePacing.isUpstreamRetryable(code: "upstream_slow", status: 504))
        XCTAssertTrue(VoicePacing.isUpstreamRetryable(code: "upstream_timeout", status: 504))
        XCTAssertTrue(VoicePacing.isUpstreamRetryable(code: "http_503", status: 503))
        XCTAssertTrue(VoicePacing.isUpstreamRetryable(code: "http_502", status: 502))
        XCTAssertFalse(VoicePacing.isUpstreamRetryable(code: "voice_hourly_limit", status: 429))
        XCTAssertFalse(VoicePacing.isUpstreamRetryable(code: "cancelled", status: 0))
        XCTAssertTrue(VoicePacing.shouldRetry(code: "upstream_slow", status: 504, attemptsSoFar: 1, talkInForce: true))
        XCTAssertFalse(VoicePacing.shouldRetry(code: "upstream_slow", status: 504, attemptsSoFar: 2, talkInForce: true),
                       "at most 2 attempts per Talk")
        XCTAssertFalse(VoicePacing.shouldRetry(code: "upstream_slow", status: 504, attemptsSoFar: 1, talkInForce: false),
                       "a Pause withdraws the Talk (T1)")
        XCTAssertTrue(VoicePacing.shouldRetry(code: "voice_too_soon", status: 429, attemptsSoFar: 1, talkInForce: true),
                      "an older server's pacing refusal is waited out once")
        XCTAssertFalse(VoicePacing.shouldRetry(code: "voice_daily_limit", status: 429, attemptsSoFar: 1, talkInForce: true))
    }

    func testDeadlineExceedsTheServerBudget() {
        XCTAssertEqual(VoicePacing.clientDeadline, 32)
        XCTAssertGreaterThan(VoicePacing.clientDeadline, VoicePacing.serverUpstreamBudget + 5)
    }

    func testConnectStages() {
        XCTAssertEqual(VoicePacing.connectStage(elapsed: 0, retrying: false), .connecting)
        XCTAssertEqual(VoicePacing.connectStage(elapsed: 4.9, retrying: false), .connecting)
        XCTAssertEqual(VoicePacing.connectStage(elapsed: 5, retrying: false), .stillConnecting)
        XCTAssertEqual(VoicePacing.connectStage(elapsed: 1, retrying: true), .retrying)
    }

    func testServerTimingParse() {
        XCTAssertEqual(ServerTiming.upstreamMs("upstream;dur=12187"), 12187)
        XCTAssertEqual(ServerTiming.upstreamMs("total;dur=13000, upstream;desc=\"openai\";dur=812.5"), 812.5)
        XCTAssertEqual(ServerTiming.upstreamMs("Upstream; DUR=\"700\""), 700)
        XCTAssertNil(ServerTiming.upstreamMs(nil))
        XCTAssertNil(ServerTiming.upstreamMs("total;dur=5"))
        XCTAssertNil(ServerTiming.upstreamMs("upstream;dur=-3"))
        XCTAssertNil(ServerTiming.upstreamMs("upstream"))
    }

    // 9. Failure copy never carries the server's detail or internal words (FIX_PLAN §4.4).
    func testStartFailureCopyIsPlain() {
        let codes = ["upstream_slow", "upstream_timeout", "upstream_error", "internal_error", "upstream_no_call_id",
                     "transport", "timeout", "no_glasses_mic", "route_not_verified", "phone_mic_not_allowed",
                     "voice_too_soon", "not_paired", "something_new_from_a_server"]
        for code in codes {
            let text = VoiceStartCopy.failureText(code)
            for banned in ["Error", "error", "DAT", "DWA", "SDK", "upstream", "HTTP", "phone mic in Settings", "_"] {
                XCTAssertFalse(text.contains(banned), "\(code): \(text)")
            }
            XCTAssertNil(text.range(of: #"\d{3,}"#, options: .regularExpression), "\(code): no number runs")
        }
        XCTAssertEqual(VoiceStartCopy.failureText("something_new_from_a_server"), "Couldn't start voice. Try again.")
        XCTAssertEqual(VoiceStartCopy.failureText("upstream_slow"), "The voice service is slow right now. Talk to try again.")
        XCTAssertFalse(VoiceStartCopy.failureText("upstream_slow").contains("shorter question"))
    }
}
