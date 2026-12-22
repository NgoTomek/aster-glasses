// s1023 L2 (HANDOFF open bug 2; docs/s1023/lens-design.md §3 and its Critique CR-1, CR-4 to CR-6, CR-8, CR-11, CR-12):
// LensController's held display starts and AppModel's gate wiring, run HOSTED (inside the Debug app: no DAT, no
// glasses) on LensDisplay's Debug-only stand-in for an attached display (`debugAttachForTests`, `debugStartsForTests`).
// The phone's state is a test double; nothing here says what iOS or the glasses do [HW].

import UIKit
import XCTest
@testable import AsterPocket

/// What the gate reads, shared by reference with the closures under test.
@MainActor
private final class Phone {
    var reading = LensGateReading(appState: "background", protectedDataAvailable: true, lockNoticeAge: nil)
    var appState = "active"
    var protectedData = true
    var now = 0.0
    var opened: [GateRelease] = []
    var settles: [Double?] = []
    var wearerAsks = 0
    var events: [LensControllerEvent] = []
}

/// s1023 L2c: a hand-moved clock for the idle frame's settle (`LensController.settleNow` / `settleWait`). Time moves only
/// when the test says so: a busy Mac can neither stretch the 3 s settle past a deadline nor end it early.
@MainActor
private final class SettleClock {
    private(set) var now: Double
    /// Every wait asked for, in seconds.
    private(set) var waits: [Double] = []
    private var sleepers: [(until: Double, wake: CheckedContinuation<Void, Never>)] = []
    var sleeping: Int { sleepers.count }

    init(at start: Double) { now = start }

    func wait(_ seconds: Double) async {
        waits.append(seconds)
        let until = now + seconds
        await withCheckedContinuation { sleepers.append((until, $0)) }
    }

    func advance(_ seconds: Double) {
        now += seconds
        let due = sleepers.filter { $0.until <= now }
        sleepers.removeAll { $0.until <= now }
        for sleeper in due { sleeper.wake.resume() }
    }
}

@MainActor
final class S1023LensGateHostTests: XCTestCase {
    private let inUse = LensGateReading(appState: "background", protectedDataAvailable: true, lockNoticeAge: nil)
    private let locked = LensGateReading(appState: "background", protectedDataAvailable: false, lockNoticeAge: nil)

    private func settle(_ seconds: Double = 0.15) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// A live conversation (no display attached yet) whose gate reads `phone.reading`.
    private func makeLens(_ phone: Phone, log: ProbeLog = .shared) async -> (LensController, LensDisplay, Task<Void, Never>) {
        let display = LensDisplay(log: log)
        display.debugAcceptSendsForTests = true
        let lens = LensController(display: display, log: log)
        lens.displayStartGate = { phone.reading }
        lens.onWearerAskedForLens = { phone.wearerAsks += 1 }
        let events = lens.events
        let pump = Task { @MainActor in for await e in events { phone.events.append(e) } }
        var v = VoiceLensSnapshot()
        v.voice = .listening
        lens.voiceChanged(v)
        await settle()
        return (lens, display, pump)
    }

    private func voice(_ lens: LensController, _ state: VoiceState) {
        var v = VoiceLensSnapshot()
        v.voice = state
        lens.voiceChanged(v)
    }

    private func card(_ lens: LensController) async -> LensToolResult {
        await lens.presentAppCard(.sources(domains: ["pret.com"], checkedAt: "13:45"), rail: LensRail(.listening, primary: .done))
    }

    // MARK: L2: the recovery's display start

    func testRecoveryStartIsHeldWhileThePhoneIsInUse() async {
        let phone = Phone()
        phone.reading = inUse
        let (lens, display, pump) = await makeLens(phone)
        defer { pump.cancel() }
        display.debugAttachForTests()       // the re-created session's display, Aster in the background, phone unlocked
        await settle()
        XCTAssertEqual(display.debugStartsForTests, 0, "no display start from the background while the phone is in use")
        XCTAssertEqual(lens.availability, .lost(.lensOff))
        XCTAssertFalse(phone.events.contains(.firstLossThisWear), "held quietly: no spoken line")
        let result = await card(lens)
        XCTAssertFalse(result.sent)
        XCTAssertEqual(result.reason, .lensOff, "the model speaks the result")
    }

    func testGateOpeningStartsTheHeldDisplayOnce() async {
        let phone = Phone()
        phone.reading = inUse
        let (lens, display, pump) = await makeLens(phone)
        defer { pump.cancel() }
        display.debugAttachForTests()
        await settle()
        phone.reading = .open                         // Aster came to the front
        lens.foregroundGateOpened(by: .appActive)
        lens.foregroundGateOpened(by: .appActive)     // CR-11: a repeated edge finds nothing
        await settle()
        XCTAssertEqual(display.debugStartsForTests, 1)
        XCTAssertEqual(lens.availability, .available)
    }

    /// The gate's edges read the gate again: an edge while the phone is still in use holds again; the lock lets it go.
    func testAnEdgeReadsTheGateAgain() async {
        let phone = Phone()
        phone.reading = inUse
        let (lens, display, pump) = await makeLens(phone)
        defer { pump.cancel() }
        display.debugAttachForTests()
        await settle()
        lens.foregroundGateOpened(by: .appActive)     // Aster was in front for a moment and is back in the background
        await settle()
        XCTAssertEqual(display.debugStartsForTests, 0)
        XCTAssertEqual(lens.availability, .lost(.lensOff))
        phone.reading = locked
        lens.foregroundGateOpened(by: .phoneLocked)
        await settle()
        XCTAssertEqual(display.debugStartsForTests, 1)
        XCTAssertEqual(lens.availability, .available)
    }

    // MARK: CR-5: the wearer's ask

    func testAWarmTalkStartsAtOnceAndLetsTheHeldCreateGo() async {
        let phone = Phone()
        phone.reading = inUse
        let (lens, display, pump) = await makeLens(phone)
        defer { pump.cancel() }
        display.debugAttachForTests()
        await settle()
        voice(lens, .paused(.userPinch))
        lens.noteWearerTalk()                         // AppModel: the conversation's `talk_<source>` activity
        voice(lens, .listening)
        await settle()
        XCTAssertEqual(display.debugStartsForTests, 1, "the wearer's Talk is never held")
        XCTAssertEqual(lens.availability, .available)
        XCTAssertEqual(phone.wearerAsks, 1, "GlassesSession's held create is let go too")
    }

    /// An audio interruption's end reopens the mic on its own (no Talk): that is not the wearer's ask.
    func testAnAutomaticMicReopenStaysGated() async {
        let phone = Phone()
        phone.reading = inUse
        let (lens, display, pump) = await makeLens(phone)
        defer { pump.cancel() }
        display.debugAttachForTests()
        await settle()
        voice(lens, .paused(.audioInterruption))
        voice(lens, .listening)
        await settle()
        XCTAssertEqual(display.debugStartsForTests, 0)
        XCTAssertEqual(lens.availability, .lost(.lensOff))
        // The wearer's own Talk lets the held start go at once.
        lens.noteWearerTalk()
        await settle()
        XCTAssertEqual(display.debugStartsForTests, 1)
    }

    /// The wearer's Hide stays until their own ask: an automatic reopen while the phone is in use leaves it hidden.
    func testAnAutomaticReopenLeavesAHiddenLensHidden() async {
        let phone = Phone()
        phone.reading = .open
        let (lens, display, pump) = await makeLens(phone)
        defer { pump.cancel() }
        display.debugAttachForTests()
        await settle()
        XCTAssertEqual(lens.availability, .available)
        lens.hideLens(source: .voice)
        await settle()
        XCTAssertEqual(lens.availability, .hidden)
        phone.reading = inUse
        voice(lens, .paused(.audioInterruption))
        voice(lens, .listening)
        await settle()
        XCTAssertEqual(lens.availability, .hidden)
        XCTAssertEqual(display.debugStartsForTests, 1)
    }

    func testShowLensIsTheWearersAsk() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("s1023-gate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = ProbeLog(directory: dir)
        let phone = Phone()
        phone.reading = inUse
        let (lens, display, pump) = await makeLens(phone, log: log)
        defer { pump.cancel() }
        display.debugAttachForTests()
        await settle()
        lens.showLens(source: .voice, deliberate: false)
        await settle()
        XCTAssertEqual(display.debugStartsForTests, 1)
        XCTAssertEqual(lens.availability, .available)
        XCTAssertGreaterThanOrEqual(phone.wearerAsks, 1)
        // The released start is the show's display retry: no second step that only resends the frame.
        let lines = try String(contentsOf: XCTUnwrap(log.fileURL), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.filter { $0.contains("\"lens_display_gate\"") && $0.contains("\"open\"") }.count, 1)
        XCTAssertFalse(lines.contains { $0.contains("already_started") })
    }

    /// The wearer's Hide drops a held start: a later gate edge starts nothing.
    func testHideDropsAHeldStart() async {
        let phone = Phone()
        phone.reading = inUse
        let (lens, display, pump) = await makeLens(phone)
        defer { pump.cancel() }
        display.debugAttachForTests()
        await settle()
        XCTAssertEqual(lens.availability, .lost(.lensOff))
        lens.hideLens(source: .voice)
        phone.reading = .open
        XCTAssertFalse(lens.foregroundGateOpened(by: .appActive))
        await settle()
        XCTAssertEqual(display.debugStartsForTests, 0)
        XCTAssertEqual(lens.availability, .hidden)
    }

    /// Review fix: a detach drops a held start (the glasses ended the session; the next attach decides again), so the
    /// session's own recovery wait is not labelled phone_in_use and a later gate edge finds nothing to release.
    func testADetachDropsAHeldStart() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("s1023-detach-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = ProbeLog(directory: dir)
        let phone = Phone()
        phone.reading = inUse
        let (lens, display, pump) = await makeLens(phone, log: log)
        defer { pump.cancel() }
        display.debugAttachForTests()
        await settle()
        XCTAssertEqual(lens.availability, .lost(.lensOff))
        display.detach()
        await settle()
        phone.reading = .open                         // Aster came to the front
        XCTAssertFalse(lens.foregroundGateOpened(by: .appActive), "no display left to start")
        let lines = try String(contentsOf: XCTUnwrap(log.fileURL), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.filter { $0.contains("\"lens_display_gate\"") && $0.contains("\"cleared\"")
                                      && $0.contains("\"detached\"") }.count, 1)
        // The re-created session's attach decides again: Aster is in front, so it starts.
        display.debugAttachForTests()
        await settle()
        XCTAssertEqual(display.debugStartsForTests, 1)
        XCTAssertEqual(lens.availability, .available)
    }

    func testConversationEndClearsTheHold() async {
        let phone = Phone()
        phone.reading = inUse
        let (lens, display, pump) = await makeLens(phone)
        defer { pump.cancel() }
        display.debugAttachForTests()
        await settle()
        await lens.conversationDidEnd()
        phone.reading = .open
        lens.foregroundGateOpened(by: .appActive)
        await settle()
        XCTAssertEqual(display.debugStartsForTests, 0, "nothing held outlives its conversation")
    }

    // MARK: CR-4: a model card after the wearer's dismiss

    func testACardAfterADismissIsHeldWhileThePhoneIsInUse() async {
        let phone = Phone()
        phone.reading = .open
        let (lens, display, pump) = await makeLens(phone)
        defer { pump.cancel() }
        lens.dismissGraceSeconds = 0.05
        display.debugAttachForTests()
        await settle()
        XCTAssertEqual(lens.availability, .available)
        XCTAssertEqual(display.debugStartsForTests, 1)
        display.debugStopByGlassesForTests()          // the wearer's two-finger dismiss
        await settle(0.3)
        XCTAssertEqual(lens.availability, .dismissed)
        phone.reading = inUse
        let held = await card(lens)
        XCTAssertFalse(held.sent)
        XCTAssertEqual(held.reason, .lensOff, "the restart is held: the card answers lens_off")
        XCTAssertEqual(lens.availability, .dismissed, "the lens stays dismissed")
        XCTAssertEqual(display.debugStartsForTests, 1)
        phone.reading = .open
        let restarting = await card(lens)
        XCTAssertEqual(restarting.reason, .userDismissedRestarting, "not stamped while held: the restart is allowed")
        await settle()
        XCTAssertEqual(display.debugStartsForTests, 2)
    }

    // MARK: CR-8: the attach of a session the wearer's act created

    func testAnAttachIsTheWearersOnlyWhenTheirActCreatedTheSession() async {
        let phone = Phone()
        phone.reading = inUse
        let (lens, display, pump) = await makeLens(phone)
        defer { pump.cancel() }
        lens.attachWearerAsked = { true }             // a Talk, Reconnect lens, or a create the wearer's ask let go
        display.debugAttachForTests()
        await settle()
        XCTAssertEqual(display.debugStartsForTests, 1)
        XCTAssertEqual(lens.availability, .available)
        // A look's session (CR-5) or an automatic recovery: the display start stays gated.
        lens.attachWearerAsked = { false }
        display.detach()
        await settle()
        display.debugAttachForTests()
        await settle()
        XCTAssertEqual(display.debugStartsForTests, 1)
        XCTAssertEqual(lens.availability, .lost(.lensOff))
    }

    func testDetachForgetsTheWantedDisplay() async {
        let display = LensDisplay()
        display.debugAttachForTests()
        let started = await display.startDisplay()
        XCTAssertTrue(started)
        XCTAssertTrue(display.debugDisplayWantedForTests)
        await display.stopDisplay()
        XCTAssertNotNil(display.lastStopAt, "L2c: the idle frame's settle counts from here")
        _ = await display.startDisplay()
        display.detach()
        XCTAssertFalse(display.debugDisplayWantedForTests, "a re-attach never starts the display by itself")
        XCTAssertFalse(display.isAttached)
    }

    // MARK: L2 / CR-12: the idle frame

    func testIdleFrameWaitsOnAnUnlockedPhoneAndShowsOnALockedOne() async {
        let phone = Phone()
        phone.reading = inUse
        let display = LensDisplay()
        display.debugAcceptSendsForTests = true
        let lens = LensController(display: display)
        lens.displayStartGate = { phone.reading }
        display.debugAttachForTests()                 // no conversation: the attach starts nothing
        await settle()
        lens.setIdleStartWanted(true, reason: "lens_attached")
        await settle()
        XCTAssertEqual(display.debugStartsForTests, 0)
        XCTAssertFalse(lens.idleStartFrameShown)
        phone.reading = locked
        lens.setIdleStartWanted(true, reason: "phone_locked")   // AppModel's refresh on the gate edge
        await settle()
        XCTAssertEqual(display.debugStartsForTests, IdleStartPolicy.startsOnLockedPhone ? 1 : 0)
        XCTAssertEqual(lens.idleStartFrameShown, IdleStartPolicy.startsOnLockedPhone)
    }

    /// Waits (bounded, real time) for `condition`; the tasks under test run in between.
    private func until(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(30)
        while !condition(), Date() < deadline { await settle(0.005) }
    }

    /// L2c through LensController (review: the settle's glue had no test). 3 Oct 11:10:59 the idle frame restarted the
    /// display 78 ms after the conversation's end stopped it; now its display start waits the settle out, then shows.
    /// The settle runs on a hand-moved clock that starts at the stop: on the real clock, a main thread stalled for 3 s on
    /// a busy Mac broke the 0.15 s check, and a stall near the settle's end could run out the 2 s deadline.
    func testTheIdleFrameWaitsTheSettleAfterADisplayStop() async throws {
        let display = LensDisplay()
        display.debugAcceptSendsForTests = true
        let lens = LensController(display: display)
        lens.displayStartGate = { .open }             // Aster in front: only the settle can hold it
        display.debugAttachForTests()
        _ = await display.startDisplay()
        await display.stopDisplay()                   // the conversation's end gave the display back
        XCTAssertEqual(display.debugStartsForTests, 1)
        // The app keeps the default settleNow, so it must read display.lastStopAt's clock: on milliseconds or wall
        // time the settle comes out 0 and the display starts again at once (the 3 Oct bug). The bounds are loose, so
        // a busy Mac cannot fail it.
        let stop = try XCTUnwrap(display.lastStopAt)
        let sinceStop = lens.settleNow() - stop
        XCTAssert(sinceStop >= 0 && sinceStop < 60, "settleNow must read display.lastStopAt's clock: \(sinceStop)")
        let clock = SettleClock(at: stop)
        lens.settleNow = { clock.now }
        lens.settleWait = { await clock.wait($0) }
        lens.setIdleStartWanted(true, reason: "mirror")
        await until { clock.sleeping == 1 }
        XCTAssertEqual(clock.waits, [IdleStartPolicy.settleAfterConversation], "the whole settle, counted from the stop")
        XCTAssertEqual(display.debugStartsForTests, 1, "no display start inside the settle")
        XCTAssertFalse(lens.idleStartFrameShown)
        clock.advance(IdleStartPolicy.settleAfterConversation + 0.01)
        await until { lens.idleStartFrameShown }
        XCTAssertTrue(lens.idleStartFrameShown, "shown once the settle is over")
        XCTAssertEqual(display.debugStartsForTests, 2)
        XCTAssertEqual(clock.waits.count, 1, "past the settle the display starts at once")
    }

    /// Each LensController owns its idle-start state (the frame's start budget, the wearer's dismiss, the pending show),
    /// and the state ends with it. It used to live in a static table keyed by ObjectIdentifier and outlive its controller:
    /// a later controller allocated at the same address inherited a spent budget (4 starts per 10 min), so its idle frame
    /// was skipped (`lens_idle_start` budget_spent) and the settle test above failed at random.
    func testTheIdleStartStateEndsWithItsController() async {
        weak var state: LensIdleStartState?
        do {
            let lens = LensController(display: LensDisplay())
            state = lens.idleStartState
            XCTAssertNotNil(state)
        }
        await until { state == nil }
        XCTAssertNil(state, "the idle-start state outlived its controller: a later controller at its address inherits it")
    }

    // MARK: S1023 fix lens-glasses#0 (review section 5): the wearer's dismiss of the idle frame is sticky

    /// The idle frame up with the phone locked in the pocket, as AppModel shows it at the lens attach (Aster in front
    /// instead if the locked-phone start is ever switched off, so the dismiss is still what is tested).
    private func makeIdleFrame(_ phone: Phone, grace: Double? = nil) async -> (LensController, LensDisplay) {
        phone.reading = IdleStartPolicy.startsOnLockedPhone ? locked : .open
        let display = LensDisplay()
        display.debugAcceptSendsForTests = true
        let lens = LensController(display: display)
        lens.displayStartGate = { phone.reading }
        if let grace { lens.dismissGraceSeconds = grace }
        display.debugAttachForTests()                 // no conversation: the attach starts nothing
        await settle()
        lens.setIdleStartWanted(true, reason: "lens_attached")
        await settle()
        return (lens, display)
    }

    /// AppModel's idle-start reading (`refreshIdleStart`): everything ready, worn and unfolded unless said otherwise.
    private func idleReading(don: String = "donned", battery: Int = 80) -> IdleStartInputs {
        var i = IdleStartInputs()
        i.flagOn = true
        i.lensAttached = true
        i.sessionStarted = true
        i.don = don
        i.hinge = "open"
        i.battery = battery
        return i
    }

    /// The idle frame's own records (the extension logs to the shared probe log) after `seq`.
    private func idleRecords(after seq: UInt64) -> [[String: JSONValue]] {
        ProbeLog.shared.tail(limit: 500).filter { $0.seq > seq && $0.ev == "lens_idle_start" }.map(\.data)
    }

    /// Review section 5: the wearer's two-finger Back on the idle frame (an unrequested display stop with the device
    /// session still attached) came back about 3 s later, up to 4 times in 10 min, with the phone in the pocket. Now
    /// nothing restarts it: not the mirror's re-ask past the settle, not the conversation's end, not the phone's gate
    /// edges, not a wear report that is not a don. The next don shows it again.
    func testAWearerDismissOfTheIdleFrameStaysUntilTheNextDon() async {
        let mark = ProbeLog.shared.tail(limit: 1).last?.seq ?? 0
        let phone = Phone()
        let (lens, display) = await makeIdleFrame(phone)
        XCTAssertTrue(lens.idleStartFrameShown)
        XCTAssertEqual(display.debugStartsForTests, 1)
        lens.noteIdleStartInputs(idleReading())       // AppModel's reading at that show
        display.debugStopByGlassesForTests()          // the wearer's two-finger Back
        lens.setIdleStartWanted(true, reason: "mirror")   // AppModel's $mirror sink
        await settle(IdleStartPolicy.settleAfterConversation + 1.2)
        XCTAssertEqual(display.debugStartsForTests, 1, "the lens never restarts a frame the wearer dismissed")
        XCTAssertFalse(lens.idleStartFrameShown)
        // The conversation-end path, the phone's gate edge and a battery report leave it dismissed.
        await lens.conversationDidEnd()
        lens.setIdleStartWanted(true, reason: "conversation_ended")
        lens.setIdleStartWanted(true, reason: GateRelease.phoneLocked.rawValue)
        lens.noteIdleStartInputs(idleReading(battery: 79))
        lens.setIdleStartWanted(true, reason: "wear")
        await settle(0.3)
        XCTAssertEqual(display.debugStartsForTests, 1, "only a don, unfold, link back, session start, lens attach or Talk")
        XCTAssertFalse(lens.idleStartFrameShown)
        let records = idleRecords(after: mark)
        XCTAssertTrue(records.contains { $0["phase"]?.stringValue == "dismissed" }, "\(records)")
        XCTAssertTrue(records.contains { $0["phase"]?.stringValue == "skipped" && $0["why"]?.stringValue == "dismissed" },
                      "logged lens_idle_start {phase: skipped, why: dismissed}: \(records)")
        // The next don (AppModel's readings: doffed, then donned) shows it again.
        lens.noteIdleStartInputs(idleReading(don: "doffed"))
        lens.setIdleStartWanted(false, reason: "doffed")
        lens.noteIdleStartInputs(idleReading())
        lens.setIdleStartWanted(true, reason: "wear")
        await settle(0.3)
        XCTAssertTrue(lens.idleStartFrameShown, "a don ends the dismiss")
        XCTAssertEqual(display.debugStartsForTests, 2)
    }

    /// The wearer's Talk ends the dismiss too: the idle frame comes back after that conversation (here at once).
    func testATalkEndsTheIdleFrameDismiss() async {
        let phone = Phone()
        let (lens, display) = await makeIdleFrame(phone, grace: 0.05)
        XCTAssertEqual(display.debugStartsForTests, 1)
        display.debugStopByGlassesForTests()
        lens.setIdleStartWanted(true, reason: "mirror")
        await settle(IdleStartPolicy.settleAfterConversation + 0.5)
        XCTAssertEqual(display.debugStartsForTests, 1, "dismissed")
        XCTAssertFalse(lens.idleStartFrameShown)
        lens.noteWearerTalk()                         // AppModel: the conversation's talk_<source> activity
        lens.setIdleStartWanted(true, reason: "conversation_ended")
        await settle(0.3)
        XCTAssertTrue(lens.idleStartFrameShown, "a Talk ends the dismiss")
        XCTAssertEqual(display.debugStartsForTests, 2)
    }

    /// A disconnect detaches the display inside the dismiss grace: that is not the wearer's dismiss, so the re-created
    /// session's display shows the idle frame again (after the settle).
    func testADisconnectInsideTheGraceIsNotAnIdleFrameDismiss() async {
        let phone = Phone()
        let (lens, display) = await makeIdleFrame(phone, grace: 0.3)
        XCTAssertEqual(display.debugStartsForTests, 1)
        display.debugStopByGlassesForTests()
        display.detach()
        display.debugAttachForTests()
        await settle(0.5)                             // past the grace
        lens.setIdleStartWanted(true, reason: "lens_attached")
        let deadline = Date().addingTimeInterval(IdleStartPolicy.settleAfterConversation + 2)
        while !lens.idleStartFrameShown, Date() < deadline { await settle(0.1) }
        XCTAssertTrue(lens.idleStartFrameShown, "a disconnect is not the wearer's dismiss")
        XCTAssertEqual(display.debugStartsForTests, 2)
    }

    // MARK: CR-1 / CR-6: AppModel's gate wiring, through its notification observers

    private func makeWiring(_ phone: Phone, settle lockSettle: Double) -> (LensGateWiring, NotificationCenter) {
        let center = NotificationCenter()
        let wiring = LensGateWiring(center: center, appState: { phone.appState },
                                    protectedDataAvailable: { phone.protectedData }, now: { phone.now },
                                    lockSettle: lockSettle)
        wiring.onOpened = { release, settle in
            phone.opened.append(release)
            phone.settles.append(settle)
        }
        wiring.start()
        return (wiring, center)
    }

    /// b79d3088 3 Oct: the lock with Aster in front (11:22:10.872), the stray activation (12.266), the background
    /// (12.297), the ask when the floor freed (18.90) with protected data still readable: locked.
    func testLockFromTheFrontStaysLockedThroughTheWiring() async {
        let phone = Phone()
        phone.now = 847.507
        let (wiring, center) = makeWiring(phone, settle: 0.05)
        defer { wiring.stop() }
        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        await settle(0.01)
        phone.now = 848.901
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await settle(0.01)
        phone.now = 848.932
        phone.appState = "background"
        phone.now = 855.538
        XCTAssertEqual(wiring.reading().decision(wearerAsked: false), .start(by: "locked"))
        XCTAssertEqual(phone.opened.first, .appActive, "the activation opens the gate edge at once")
        await settle(0.25)
        XCTAssertEqual(phone.opened.last, .phoneLocked, "CR-6: one re-ask after the lock settle")
        XCTAssertEqual(phone.settles.last ?? nil, 0.05)
        XCTAssertEqual(phone.opened.filter { $0 == .phoneLocked }.count, 1)
    }

    /// CR-6: an unlock inside the settle cancels the lock's re-ask; the paired unlock notices are harmless (CR-11).
    func testAnUnlockCancelsTheLockReleaseAndClearsTheNotice() async {
        let phone = Phone()
        phone.now = 100
        let (wiring, center) = makeWiring(phone, settle: 0.1)
        defer { wiring.stop() }
        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        await settle(0.01)
        phone.now = 101.5
        center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await settle(0.3)
        XCTAssertTrue(phone.opened.isEmpty)
        XCTAssertNil(wiring.lockClock.noticeAt)
        phone.appState = "background"
        XCTAssertEqual(wiring.reading().decision(wearerAsked: false), .wait(why: "phone_in_use"))
    }
}
