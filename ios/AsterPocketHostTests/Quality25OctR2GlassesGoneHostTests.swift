// s1025 r2 (item 7) through the REAL ConversationController: the glasses disconnect and do not come back (89ce5b9e
// 11:59:08). After the wait (shortened here) the phone says so once: a phone notice and the Live Activity hook, never a
// spoken line. The link edges are what AppModel forwards from GlassesSession's device state. Nothing here is
// hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class Quality25OctR2GlassesGoneHostTests: XCTestCase {
    func testGlassesThatDoNotComeBackAreToldOnThePhoneOnceNeverSpoken() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.addOns.glassesGoneAfter = 0.2
        var alerts: [String] = []
        h.conversation.addOns.onGlassesGone = { alerts.append($0) }
        h.conversation.glassesLinkChanged(connected: false)
        h.conversation.glassesGoneTick()
        XCTAssertTrue(alerts.isEmpty, "not at once")
        await h.settle(0.3)
        h.conversation.glassesGoneTick()
        XCTAssertEqual(h.conversation.notice?.id, GlassesGoneWatch.noticeId)
        XCTAssertEqual(h.conversation.notice?.phoneText, GlassesGoneWatch.phoneText)
        XCTAssertNil(h.conversation.notice?.spoken, "never a spoken line: the only speaker left is the phone's")
        XCTAssertEqual(alerts, [GlassesGoneWatch.phoneText], "the Live Activity line, once")
        XCTAssertTrue(h.creates.isEmpty)
        XCTAssertEqual(h.records("glasses_gone").last?.data["phase"]?.stringValue, "noticed")
        h.conversation.glassesGoneTick()
        XCTAssertEqual(alerts.count, 1, "once per disconnect")
        h.conversation.glassesLinkChanged(connected: true)
        XCTAssertNotEqual(h.conversation.notice?.id, GlassesGoneWatch.noticeId, "cleared once they are back")
    }

    /// s1025 r2 fix-up (skeptic should-fix): through the controller's own tick (the timer's path), not by calling
    /// `glassesGoneTick` directly: with the call removed from `tick()` every test stayed green.
    func testTheControllersTickSaysTheGlassesAreGone() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.addOns.glassesGoneAfter = 0.2
        var alerts: [String] = []
        h.conversation.addOns.onGlassesGone = { alerts.append($0) }
        h.conversation.glassesLinkChanged(connected: false)
        h.conversation.debugTickForTests()
        XCTAssertTrue(alerts.isEmpty, "not at once")
        await h.settle(0.3)
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.conversation.notice?.id, GlassesGoneWatch.noticeId)
        XCTAssertEqual(alerts, [GlassesGoneWatch.phoneText])
        h.conversation.debugTickForTests()
        XCTAssertEqual(alerts.count, 1, "once per disconnect")
    }

    /// s1025 r2 fix-up (skeptic should-fix): AppModel forwards the glasses' link from GlassesSession's device state, on
    /// the app's own model and pump (round 2's two AppModel lines were build-checked only), and wires the Live Activity
    /// line. s1025 r3 (T2): and the don, so a drop with the don doffed reaches the conversation as the wearer taking them
    /// off. Restores the link and the don afterwards.
    func testTheAppForwardsTheGlassesLinkToTheConversation() async throws {
        let model = try XCTUnwrap(AppModel.debugLiveForTests, "the app's own model")
        XCTAssertNotNil(model.conversation.addOns.onGlassesGone, "the Live Activity line is wired")
        func info(_ link: String, don: String = "donned") -> GlassesDeviceInfo {
            GlassesDeviceInfo(identifier: "test-glasses", name: "Test glasses", type: "Meta Ray-Ban Display",
                              supportsDisplay: true, link: link, compatibility: "compatible", batteryLevel: 80,
                              don: don, hinge: "open", thermal: "nominal")
        }
        func waitFor(_ condition: () -> Bool) async {
            let deadline = Date().addingTimeInterval(3)
            while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
        }
        model.glasses.debugYieldForTests(.deviceState(info("disconnected")))
        await waitFor { model.conversation.addOns.glassesGone.downSince != nil }
        XCTAssertNotNil(model.conversation.addOns.glassesGone.downSince, "the disconnect reached the conversation")
        model.glasses.debugYieldForTests(.deviceState(info("connected")))
        await waitFor { model.conversation.addOns.glassesGone.downSince == nil }
        XCTAssertNil(model.conversation.addOns.glassesGone.downSince, "back: the episode ends")
        model.glasses.debugYieldForTests(.deviceState(info("disconnected", don: "doffed")))
        await waitFor { model.conversation.addOns.glassesGone.doffedAtDrop }
        XCTAssertTrue(model.conversation.addOns.glassesGone.doffedAtDrop, "the doffed reading reached the conversation")
        model.glasses.debugYieldForTests(.deviceState(info("connected")))
        await waitFor { model.conversation.addOns.glassesGone.downSince == nil }
        XCTAssertFalse(model.conversation.addOns.glassesGone.doffedAtDrop, "back: the episode ends")
        XCTAssertEqual(model.conversation.addOns.glassesGone.don, "donned", "restored")
    }

    /// A drop shorter than the wait (the 14.3 s clean return) is never noticed.
    func testAShortDropIsNeverNoticed() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.addOns.glassesGoneAfter = 0.3
        var alerts: [String] = []
        h.conversation.addOns.onGlassesGone = { alerts.append($0) }
        h.conversation.glassesLinkChanged(connected: false)
        await h.settle(0.1)
        h.conversation.glassesLinkChanged(connected: true)
        await h.settle(0.3)
        h.conversation.glassesGoneTick()
        XCTAssertTrue(alerts.isEmpty)
        XCTAssertNotEqual(h.conversation.notice?.id, GlassesGoneWatch.noticeId)
    }

    /// No conversation: nothing is said.
    func testWithoutAConversationNothingIsSaid() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.phase = .off
        h.conversation.addOns.glassesGoneAfter = 0.1
        var alerts: [String] = []
        h.conversation.addOns.onGlassesGone = { alerts.append($0) }
        h.conversation.glassesLinkChanged(connected: false)
        await h.settle(0.2)
        h.conversation.glassesGoneTick()
        XCTAssertTrue(alerts.isEmpty)
    }

    // MARK: s1025 r3 (T2): only when the glasses are really gone

    /// The glasses' own audio up: a synthetic glasses-named Bluetooth HFP port in the live route.
    private static let glassesPorts = [PortSnapshot(portType: "BluetoothHFP", portName: "Ray-Ban Display Test", uid: "test-hfp")]
    /// The glasses' audio gone: the phone's own mic and receiver.
    private static let phonePorts = [PortSnapshot(portType: "MicrophoneBuiltIn", portName: "Test Microphone", uid: "test-mic"),
                                     PortSnapshot(portType: "Receiver", portName: "Test Receiver", uid: "test-receiver")]
    private static let phoneRoute = RouteSnapshot(monoNs: ProbeClock.monoNs(), category: "AVAudioSessionCategoryPlayAndRecord",
                                                  mode: "AVAudioSessionModeVoiceChat", inputs: [phonePorts[0]],
                                                  outputs: [phonePorts[1]], sampleRate: 16_000, ioBufferDuration: 0.02,
                                                  inputNumberOfChannels: 1, outputNumberOfChannels: 1)

    private static func skips(_ h: R2BHarness) -> [String?] {
        h.records("glasses_gone").filter { $0.data["phase"]?.stringValue == "skipped" }.map { $0.data["why"]?.stringValue }
    }

    /// Only the lens link is down and the glasses' own audio stays up: no notice and no alert after the wait, the skip
    /// logged once. When the audio then goes (its route change, as the HFP drop at 25 Oct 11:58:34.9), the notice comes
    /// after the wait, counted from that edge.
    func testWithTheGlassesAudioUpNothingIsSaidUntilItGoes() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.addOns.glassesGoneAfter = 0.3
        var ports = Self.glassesPorts
        h.conversation.addOns.liveRoutePorts = { ports }
        var alerts: [String] = []
        h.conversation.addOns.onGlassesGone = { alerts.append($0) }
        h.conversation.glassesLinkChanged(connected: false, don: "donned")
        h.conversation.debugTickForTests()
        await h.settle(0.4)
        h.conversation.debugTickForTests()
        h.conversation.debugTickForTests()
        XCTAssertTrue(alerts.isEmpty, "the glasses' own audio is up: they are not gone")
        XCTAssertNotEqual(h.conversation.notice?.id, GlassesGoneWatch.noticeId)
        XCTAssertEqual(Self.skips(h), ["audio_up"], "logged once per disconnect")

        ports = Self.phonePorts
        h.conversation.handle(audioEvent: .routeChanged(reason: "oldDeviceUnavailable", snapshot: Self.phoneRoute))
        h.conversation.debugTickForTests()
        XCTAssertTrue(alerts.isEmpty, "counted from the audio's edge, not the link's")
        await h.settle(0.4)
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.conversation.notice?.id, GlassesGoneWatch.noticeId)
        XCTAssertNil(h.conversation.notice?.spoken)
        XCTAssertEqual(alerts, [GlassesGoneWatch.phoneText])
        XCTAssertEqual(h.records("glasses_gone").last?.data["phase"]?.stringValue, "noticed")
        XCTAssertEqual(Self.skips(h), ["audio_up"])
    }

    /// A route change that never reached the conversation: the tick reads the live route again (at most once a second),
    /// and the notice still comes once the glasses' own audio is gone, counted from that reading.
    func testTheTickReadsTheGlassesAudioAgain() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.addOns.glassesGoneAfter = 0.3
        var ports = Self.glassesPorts
        h.conversation.addOns.liveRoutePorts = { ports }
        var alerts: [String] = []
        h.conversation.addOns.onGlassesGone = { alerts.append($0) }
        h.conversation.glassesLinkChanged(connected: false, don: "donned")
        h.conversation.debugTickForTests()
        ports = Self.phonePorts   // no route change comes
        h.conversation.debugTickForTests()
        XCTAssertTrue(h.conversation.addOns.glassesGone.audioUp, "read at most once a second")
        await h.settle(1.05)
        h.conversation.debugTickForTests()
        XCTAssertFalse(h.conversation.addOns.glassesGone.audioUp)
        XCTAssertTrue(alerts.isEmpty, "counted from that reading")
        await h.settle(0.4)
        h.conversation.debugTickForTests()
        XCTAssertEqual(alerts, [GlassesGoneWatch.phoneText])
    }

    /// The don read doffed at the drop (25 Oct 11:53:25.4 and 11:59:08.3: the wearer took them off): never, even with
    /// the glasses' audio gone; the skip logged once.
    func testADropWithTheDonDoffedIsNeverTold() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.addOns.glassesGoneAfter = 0.2
        h.conversation.addOns.liveRoutePorts = { Self.phonePorts }
        var alerts: [String] = []
        h.conversation.addOns.onGlassesGone = { alerts.append($0) }
        h.conversation.glassesLinkChanged(connected: true, don: "doffed")   // the doff reading before the drop
        h.conversation.glassesLinkChanged(connected: false, don: "doffed")
        h.conversation.debugTickForTests()
        await h.settle(0.3)
        h.conversation.debugTickForTests()
        await h.settle(0.3)
        h.conversation.debugTickForTests()
        XCTAssertTrue(alerts.isEmpty)
        XCTAssertNotEqual(h.conversation.notice?.id, GlassesGoneWatch.noticeId)
        XCTAssertEqual(Self.skips(h), ["doffed"])
    }

    /// The wearer pauses (a pinch), then the link drops: never, even with the glasses' audio gone; the skip logged once.
    /// The wearer's pauses are theirs (pinch, voice, phone, Live Activity, Shortcut, a temple tap, the doff pause), not a
    /// call's, Siri's, other audio's, a lost route's or a lost mic's.
    func testTheWearerPausedThenTheLinkDroppedIsNeverTold() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.addOns.glassesGoneAfter = 0.2
        h.conversation.addOns.liveRoutePorts = { Self.phonePorts }
        var alerts: [String] = []
        h.conversation.addOns.onGlassesGone = { alerts.append($0) }
        h.conversation.pauseMic(cause: .userPinch)
        XCTAssertFalse(h.conversation.gate.isOpen)
        h.conversation.glassesLinkChanged(connected: false, don: "donned")
        h.conversation.debugTickForTests()
        await h.settle(0.3)
        h.conversation.debugTickForTests()
        await h.settle(0.3)
        h.conversation.debugTickForTests()
        XCTAssertTrue(alerts.isEmpty)
        XCTAssertNotEqual(h.conversation.notice?.id, GlassesGoneWatch.noticeId)
        XCTAssertEqual(Self.skips(h), ["paused"])

        for cause in PauseCause.allCases {
            h.conversation.gate.open(.userTalk)
            h.conversation.pauseMic(cause: cause)
            XCTAssertFalse(h.conversation.gate.isOpen, cause.rawValue)
            XCTAssertEqual(h.conversation.wearerPauseHolds, GlassesGoneWatch.wearerPauses.contains(cause), cause.rawValue)
        }
    }

    // MARK: Quality 25 Oct r3 follow-ups (the gone check's should-fixes)

    /// The glasses drop for good (link down, the don donned, the glasses' own audio gone) after `paused`; then the ticks
    /// past the wait. Returns the Live Activity lines told.
    private func dropForGood(after paused: (ConversationController) -> Void) async -> (R2BHarness, [String]) {
        let h = R2BHarness()
        await h.start()
        h.conversation.addOns.glassesGoneAfter = 0.2
        h.conversation.addOns.liveRoutePorts = { Self.phonePorts }
        var alerts: [String] = []
        h.conversation.addOns.onGlassesGone = { alerts.append($0) }
        paused(h.conversation)
        h.conversation.glassesLinkChanged(connected: false, don: "donned")
        h.conversation.debugTickForTests()
        await h.settle(0.3)
        h.conversation.debugTickForTests()
        await h.settle(0.3)
        h.conversation.debugTickForTests()
        return (h, alerts)
    }

    /// Should-fix 0: a call, Siri or other audio that lands on the wearer's own pause takes `closedAs` (a hold on top of
    /// a pause, §5.10), and the pause rule read only that: a real drop then was told, the phone notice and the Live
    /// Activity line, though the conversation stays paused after the call. The wearer's own pause is kept apart now: never
    /// told, the skip "paused" logged once. A pinch made while a call already holds the mic is the wearer's pause too.
    /// A Talk ends it: with the glasses gone it fails the route check, and the notice comes as before (round 3's
    /// founder question 2 is still open).
    func testAnInterruptionOnTopOfTheWearersPauseNeverMakesTheGlassesGoneTold() async {
        for interruption in [PauseCause.call, .siri, .audioInterruption] {
            let (h, alerts) = await dropForGood { c in
                c.pauseMic(cause: .userPinch)
                c.pauseMic(cause: interruption)
                XCTAssertEqual(c.closedAs, .paused(interruption), "\(interruption): it takes closedAs (§5.10)")
            }
            XCTAssertTrue(alerts.isEmpty, "\(interruption): never told")
            XCTAssertNotEqual(h.conversation.notice?.id, GlassesGoneWatch.noticeId, interruption.rawValue)
            XCTAssertEqual(Self.skips(h), ["paused"], "\(interruption): the skip, once")
            h.cleanUp()
        }
        do {
            let (h, alerts) = await dropForGood { c in
                c.pauseMic(cause: .call)
                c.pauseMic(cause: .userPinch)
                XCTAssertEqual(c.closedAs, .paused(.call), "the call still holds")
            }
            XCTAssertTrue(alerts.isEmpty, "a pinch during the call: never told")
            XCTAssertEqual(Self.skips(h), ["paused"])
            h.cleanUp()
        }
        do {
            let (h, alerts) = await dropForGood { c in
                c.pauseMic(cause: .userPinch)
                c.pauseMic(cause: .call)
            }
            XCTAssertTrue(alerts.isEmpty)
            let opened = await h.conversation.talk(source: .phoneApp)
            XCTAssertFalse(opened, "the glasses are gone: the route check refuses the mic")
            h.conversation.debugTickForTests()
            XCTAssertEqual(h.records("glasses_gone").last?.data["phase"]?.stringValue, "noticed", "a Talk ends the pause")
            h.cleanUp()
        }
    }

    /// Nit 3 (two lines no test pinned): (a) with the mic open the wearer has not paused, even when `closedAs` still names
    /// a pause of theirs (the reconnecting Talk opens the mic without resetting it): a real drop is told. (b) A new drop
    /// reads the glasses' own audio at its first tick, however soon after the last reading (the once-a-second limit
    /// starts again with each drop): a quick re-drop never runs on a reading from before it.
    func testAnOpenMicIsNoPauseAndANewDropReadsTheGlassesAudioAtOnce() async {
        do {
            let (h, alerts) = await dropForGood { c in
                c.pauseMic(cause: .userPinch)
                c.gate.open(.userTalk)   // as the reconnecting Talk opens it: closedAs is left as it was
                XCTAssertEqual(c.closedAs, .paused(.userPinch))
            }
            XCTAssertTrue(h.conversation.gate.isOpen)
            XCTAssertEqual(alerts, [GlassesGoneWatch.phoneText], "the mic is open: told")
            h.cleanUp()
        }
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        var ports = Self.glassesPorts
        h.conversation.addOns.liveRoutePorts = { ports }
        h.conversation.glassesLinkChanged(connected: false, don: "donned")
        h.conversation.debugTickForTests()
        XCTAssertTrue(h.conversation.addOns.glassesGone.audioUp, "read at the first tick")
        h.conversation.glassesLinkChanged(connected: true, don: "donned")
        ports = Self.phonePorts
        h.conversation.glassesLinkChanged(connected: false, don: "donned")   // well within a second of that reading
        h.conversation.debugTickForTests()
        XCTAssertFalse(h.conversation.addOns.glassesGone.audioUp, "the new drop's first tick reads the route again")
    }
}
