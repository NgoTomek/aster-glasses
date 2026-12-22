// Patch M3 review round: tests for the five verified review findings.
// 1 Settings › Allow in Meta AI during a pending request no longer starts a second DAT request
//   (SingleFlightRequest + CameraPermissionFlow.settingsTapKeepsFlow).
// 2 The cold-Talk hold (lens race + HFP gate) is one bounded budget (ColdTalkHold, 7 s).
// 3 A start that fails with HFP up asks the paced HFP-up policy once (StartFollowUp).
// 4 A cancelled / older camera task never resets a newer flow (CameraPermissionFlow.ownsFlow).
// The hostless bundle cannot build GlassesSession / ConversationController: these drive the pure pieces those
// call, with the same arithmetic. Nothing here proves hardware behaviour [HW].

import XCTest

@MainActor
final class M3ReviewCameraRequestTests: XCTestCase {

    /// A fake DAT request: the first call waits until `answer` is called; a second call while the first is
    /// pending fails at once like MWDATCore's `PermissionError.requestInProgress` (mapped to `.unknown`).
    @MainActor
    private final class FakeMetaAI {
        var calls = 0
        var pending = false
        private var continuation: CheckedContinuation<CameraPermission, Never>?

        func request() async -> CameraPermission {
            calls += 1
            if pending { return .unknown }   // requestInProgress
            pending = true
            return await withCheckedContinuation { continuation = $0 }
        }

        func answer(_ p: CameraPermission) {
            pending = false
            continuation?.resume(returning: p)
            continuation = nil
        }
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    func testASecondRequestWhileOneIsPendingJoinsItInsteadOfFailing() async {
        let meta = FakeMetaAI()
        let single = SingleFlightRequest<CameraPermission>()
        let first = Task { @MainActor in await single.run { await meta.request() } }
        await settle()
        XCTAssertTrue(single.inFlight)
        // The Settings tap (or a new flow) asks again while Meta AI is still asking.
        let second = Task { @MainActor in await single.run { await meta.request() } }
        await settle()
        XCTAssertEqual(meta.calls, 1, "no second DAT request (it would throw requestInProgress)")
        meta.answer(.granted)
        let a = await first.value
        let b = await second.value
        XCTAssertEqual(a.value, .granted)
        XCTAssertFalse(a.joined)
        XCTAssertEqual(b.value, .granted, "the joined caller gets the real answer, not 'not answered'")
        XCTAssertTrue(b.joined)
        XCTAssertEqual(single.joined, 1)
        XCTAssertFalse(single.inFlight)
    }

    func testWithoutTheGuardTheSecondRequestEndsAsNotAnswered() async {
        // The bug the review found, reproduced on the fake: a direct second request fails at once.
        let meta = FakeMetaAI()
        let first = Task { @MainActor in await meta.request() }
        await settle()
        let second = await meta.request()
        XCTAssertEqual(second, .unknown)
        var flow = CameraPermissionFlow()
        _ = flow.start(question: nil, cameraWanted: true, permission: .denied, now: 0)
        flow.requestStarted()
        XCTAssertEqual(flow.requestFinished(permission: second, conversationLive: true), .notAnswered,
                       "what the wearer used to hear while Meta AI was still asking")
        meta.answer(.granted)
        _ = await first.value
    }

    func testCancellingTheFirstCallerDoesNotAbandonTheRequest() async {
        let meta = FakeMetaAI()
        let single = SingleFlightRequest<CameraPermission>()
        let first = Task { @MainActor in await single.run { await meta.request() } }
        await settle()
        first.cancel()
        let second = Task { @MainActor in await single.run { await meta.request() } }
        await settle()
        XCTAssertEqual(meta.calls, 1)
        meta.answer(.granted)
        let b = await second.value
        XCTAssertEqual(b.value, .granted)
        // After it settled, a new request is a real one again.
        let third = Task { @MainActor in await single.run { await meta.request() } }
        await settle()
        XCTAssertEqual(meta.calls, 2)
        meta.answer(.denied)
        let c = await third.value
        XCTAssertEqual(c.value, .denied)
        XCTAssertFalse(c.joined)
    }

    /// The device-test path: voice look, Meta AI opens, the wearer comes back and taps Settings › Allow in Meta
    /// AI within 5 s, then allows. The flow is kept (no "not answered" line) and the grant renews the call.
    func testSettingsTapDuringTheRequestKeepsTheFlowAndTheGrantRenews() {
        var flow = CameraPermissionFlow()
        XCTAssertEqual(flow.start(question: "what am I looking at", cameraWanted: true, permission: .denied, now: 0), .begin)
        flow.requestStarted()
        let seq = 1
        XCTAssertTrue(CameraPermissionFlow.settingsTapKeepsFlow(phase: flow.phase), "kept: no reset, no new flow")
        XCTAssertTrue(CameraPermissionFlow.ownsFlow(seq, current: seq), "the request's answer is not stale")
        XCTAssertEqual(flow.requestFinished(permission: .granted, conversationLive: true), .renew)
        XCTAssertEqual(flow.renewed(), "what am I looking at", "the wearer's question is asked once, without asking again")
    }

    /// Finding 4: a voice look still announcing, then a Settings tap within 1 s, then a grant. The tap keeps the
    /// announcing flow (nothing is cancelled), and an older task could never reset a newer flow anyway.
    func testAnOlderTaskNeverResetsANewerFlow() {
        var flow = CameraPermissionFlow()
        _ = flow.start(question: "what is this", cameraWanted: true, permission: .denied, now: 0)
        XCTAssertEqual(flow.phase, .announcing)
        XCTAssertTrue(CameraPermissionFlow.settingsTapKeepsFlow(phase: flow.phase), "a tap while announcing keeps it")
        XCTAssertFalse(CameraPermissionFlow.ownsFlow(1, current: 2), "an older task (flow 1) leaves flow 2 alone")
        XCTAssertTrue(CameraPermissionFlow.ownsFlow(2, current: 2))
        flow.requestStarted()
        XCTAssertEqual(flow.requestFinished(permission: .granted, conversationLive: true), .renew,
                       "the grant is applied (it used to be dropped from .idle)")
    }
}

final class M3ReviewColdTalkHoldTests: XCTestCase {

    /// The cold-Talk timeline with GlassesSession's arithmetic: the race (`TalkLensWait.maxWait`) with an inline
    /// wait `w` (only when it fits) and a create lasting `d`, then the gate (in flight, then quiet).
    /// `prevTransition`: the last session transition before the Talk (seconds, relative to the Talk).
    /// Returns (total seconds to HFP, quiet seconds waited, create finished before HFP).
    private func simulate(deferral: Double?, create d: Double, prevTransition: Double = -10,
                          budget: Double? = ColdTalkHold.budget) -> (total: Double, quiet: Double, finished: Bool) {
        let maxWait = TalkLensWait.maxWait
        var w = 0.0
        if let deferral {
            if let inline = TalkLensWait.inlineWait(.after(seconds: deferral, reason: "min_gap"), remaining: maxWait,
                                                    hfpActive: false) {
                w = inline + 0.05
            } else {
                return (0, 0, false)   // no inline wait: the create is scheduled later, nothing in flight now
            }
        }
        let createEnd = w + d
        let race = min(maxWait, createEnd)
        func remaining(_ t: Double) -> Double? { budget.map { max(0, $0 - t) } }
        var t = race
        if createEnd > t {
            let cap = ColdTalkHold.inFlightCap(remaining: remaining(t), inFlightMax: 8, quietMax: 3)
            t += min(cap, createEnd - t)
        }
        let finished = createEnd <= t
        let last = finished ? createEnd : prevTransition
        let quiet = ColdTalkHold.quietWait(age: t - last, quiet: SessionLifecyclePolicy.hfpQuiet, quietMax: 3,
                                           remaining: remaining(t))
        return (t + quiet, quiet, finished)
    }

    /// The review's worst case: Talk right after a failed create (.after 3.0 s, min_gap), sleep 3.05 s, the
    /// create blocks 8+ s (device wait). Before: race 4 s + in flight to ~12 s + quiet to ~15 s.
    func testTheReviewersWorstCaseIsBounded() {
        let before = simulate(deferral: 3.0, create: 8.5, budget: nil)
        XCTAssertGreaterThan(before.total, 12, "without the budget the hold ran past 12 s (the review measured ~15 s)")
        let now = simulate(deferral: 3.0, create: 9)
        XCTAssertLessThanOrEqual(now.total, ColdTalkHold.budget + 1e-9)
    }

    func testEveryTimelineStaysInsideTheBudget() {
        for deferral in [nil, 0.5, 1, 2, 3, 3.05, 3.7] as [Double?] {
            for d in [0.05, 0.1, 0.5, 1, 2, 3, 4, 6, 8, 15, 31] {
                for prev in [-30.0, -2, -0.5] {
                    let r = simulate(deferral: deferral, create: d, prevTransition: prev)
                    XCTAssertLessThanOrEqual(r.total, ColdTalkHold.budget + 1e-9,
                                             "deferral \(String(describing: deferral)) create \(d) prev \(prev)")
                }
            }
        }
    }

    func testAFinishedCreateKeepsItsWholeQuietWait() {
        // No deferral, a quick create: 0.1 s + the full 3 s quiet (the rule is never shortened for it).
        let quick = simulate(deferral: nil, create: 0.1)
        XCTAssertTrue(quick.finished)
        XCTAssertEqual(quick.quiet, 3, accuracy: 1e-9)
        XCTAssertEqual(quick.total, 3.1, accuracy: 1e-9)
        // Typical M3a case: a 2.5 s inline wait, a 0.5 s create, then 3 s quiet: about 6 s to the mic.
        let typical = simulate(deferral: 2.5, create: 0.5)
        XCTAssertTrue(typical.finished)
        XCTAssertEqual(typical.quiet, 3, accuracy: 1e-9)
        XCTAssertEqual(typical.total, 6.05, accuracy: 1e-9)
    }

    func testCapsWithoutABudgetAreTheOldOnes() {
        XCTAssertEqual(ColdTalkHold.inFlightCap(remaining: nil, inFlightMax: 8, quietMax: 3), 8)
        XCTAssertEqual(ColdTalkHold.quietWait(age: 1, quiet: 3, quietMax: 3, remaining: nil), 2, accuracy: 1e-9)
        XCTAssertEqual(ColdTalkHold.inFlightCap(remaining: 3, inFlightMax: 8, quietMax: 3), 0, "a full quiet still fits")
        XCTAssertEqual(ColdTalkHold.inFlightCap(remaining: 5, inFlightMax: 8, quietMax: 3), 2)
        XCTAssertEqual(ColdTalkHold.quietWait(age: 0, quiet: 3, quietMax: 3, remaining: 1), 1, accuracy: 1e-9)
        XCTAssertEqual(ColdTalkHold.quietWait(age: 0, quiet: 3, quietMax: 3, remaining: 0), 0)
        XCTAssertGreaterThanOrEqual(ColdTalkHold.budget, TalkLensWait.maxWait + 3, "the race and a full quiet fit")
    }
}

final class M3ReviewStartFollowUpTests: XCTestCase {

    private func asks(sessionUp: Bool = false, hfpActive: Bool = true, conversationLive: Bool = true,
                      autoRestart: Bool = true, scheduled: Bool = false, hfpEdgeSkipped: Bool = true,
                      lensNeverUp: Bool = true, alreadyAsked: Bool = false) -> Bool {
        StartFollowUp.shouldAsk(sessionUp: sessionUp, hfpActive: hfpActive, conversationLive: conversationLive,
                                autoRestart: autoRestart, scheduled: scheduled, hfpEdgeSkipped: hfpEdgeSkipped,
                                lensNeverUp: lensNeverUp, alreadyAsked: alreadyAsked)
    }

    func testTheRules() {
        XCTAssertTrue(asks())
        XCTAssertTrue(asks(hfpEdgeSkipped: false), "a lens never up this conversation is enough")
        XCTAssertTrue(asks(lensNeverUp: false), "the skipped HFP-up edge is enough (M1 rules then decide)")
        XCTAssertFalse(asks(hfpEdgeSkipped: false, lensNeverUp: false))
        XCTAssertFalse(asks(sessionUp: true))
        XCTAssertFalse(asks(hfpActive: false), "HFP down: the HFP-up edge asks when it comes")
        XCTAssertFalse(asks(conversationLive: false))
        XCTAssertFalse(asks(autoRestart: false))
        XCTAssertFalse(asks(scheduled: true), "a pending create / waiting trigger / another start already asks")
        XCTAssertFalse(asks(alreadyAsked: true), "once per HFP-up episode (no loop on a create that never counts)")
    }

    /// The review's scenario: the cold Talk's create is noted with HFP down, HFP comes up while it is in flight
    /// (the edge asks nothing), then the create fails (start_timeout -> stoppedNoReason). The follow-up asks, and
    /// the paced policy answers with a wait, not a refusal; the lens is not left off until a pause.
    func testATalkCreateThatFailsAfterHFPCameUpIsFollowedUp() {
        var p = SessionLifecyclePolicy()
        p.linkChanged(connected: true, now: 0)
        p.noteCreate(.talk, now: 6.7)
        p.conversationBegan()
        p.hfpChanged(active: true, now: 10.9)             // HFP up while the create is in flight
        p.sessionEnded(.stoppedNoReason, now: 21.7)       // start_timeout, 15 s after the create
        XCTAssertFalse(p.lastCreateFailedWithHFP, "created with HFP down: M1's stop rule does not apply")
        XCTAssertTrue(p.lensNeverUpThisConversation)
        XCTAssertTrue(asks(hfpEdgeSkipped: true, lensNeverUp: p.lensNeverUpThisConversation))
        let d = p.decide(.sessionEnded, conversationLive: true, now: 21.8)
        if case .refused(let reason) = d { XCTFail("refused \(reason): the lens would stay off until a pause") }
        XCTAssertNotEqual(d, .waitForTrigger)
    }

    func testAFollowUpCreateMadeWithHFPUpThatFailsStillStopsHFPUpCreates() {
        var p = SessionLifecyclePolicy()
        p.linkChanged(connected: true, now: 0)
        p.conversationBegan()
        p.hfpChanged(active: true, now: 1)
        p.noteCreate(.sessionEnded, now: 40)              // the follow-up's create, with HFP up
        p.sessionEnded(.stoppedNoReason, now: 41)
        XCTAssertTrue(p.lastCreateFailedWithHFP)
        XCTAssertEqual(p.decide(.sessionEnded, conversationLive: true, now: 60), .refused(reason: "hfp_active"),
                       "the wedge guard holds: no loop of HFP-up creates")
    }
}
