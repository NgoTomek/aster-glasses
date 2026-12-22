// s1025 r2 (item 4) through the REAL ConversationController, ToolRouter and LensController: once the glasses' audio
// drops, nothing of Aster's plays on the phone. 25 Oct (boot 89ce5b9e): the lens line's create went at 11:58:34.568,
// HFP dropped at 34.923, the line's response was created at 35.001 and played 8 s on the receiver (37.1-45.1). The route
// changes are synthetic snapshots (port types as AVAudioSession names them); the playout evidence is a Debug override.
// Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class Quality25OctR2ReceiverHostTests: XCTestCase {
    private static func route(output type: String) -> RouteSnapshot {
        let input = type == "Receiver" ? "MicrophoneBuiltIn" : "BluetoothHFP"
        return RouteSnapshot(monoNs: ProbeClock.monoNs(), category: "AVAudioSessionCategoryPlayAndRecord",
                             mode: "AVAudioSessionModeVoiceChat",
                             inputs: [PortSnapshot(portType: input, portName: "in", uid: "in")],
                             outputs: [PortSnapshot(portType: type, portName: "out", uid: "out")],
                             sampleRate: 16_000, ioBufferDuration: 0.02, inputNumberOfChannels: 1, outputNumberOfChannels: 1)
    }

    private static let receiver = route(output: "Receiver")
    private static let glasses = route(output: "BluetoothHFP")

    /// The 25 Oct order: the line's create goes while the glasses' audio is up, HFP drops, and the line's response is
    /// created on the phone's route. It is cut before a word, and the phone's own speaker is muted for Aster's speech.
    func testALineCreatedAfterTheGlassesAudioDroppedIsCutBeforeAWord() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.lens.handle(directive: .lensLost(.lensOff))
        h.conversation.handle(lensEvent: .firstLossThisWear)
        for _ in 0..<35 { h.tick() }
        XCTAssertEqual(h.creates.count, 1, "the lens line's create")
        h.conversation.addOns.liveOutputTypes = { ["Receiver"] }   // the live route, as on 25 Oct (not the simulator's)
        h.conversation.handle(audioEvent: .routeChanged(reason: "oldDeviceUnavailable", snapshot: Self.receiver))
        XCTAssertTrue(h.realtime.remotePlayoutMuted, "nothing of Aster's plays on the phone")
        XCTAssertEqual(h.records("speech_output").last?.data["phone_speaker"], .bool(true))
        h.server(.responseCreated(responseId: "resp_line", metadata: ["aster_line": "l1"]))
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_line")])
    }

    /// A reply still playing when the glasses' audio drops is cut at once, its audio on the phone dropped.
    func testAReplyPlayingWhenTheGlassesAudioDropsIsCutAtOnce() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.server(.responseCreated(responseId: "resp_reply"))
        h.server(.outputTranscriptDelta(responseId: "resp_reply", delta: "A synthetic answer that is still playing. "))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.handle(audioEvent: .routeChanged(reason: "oldDeviceUnavailable", snapshot: Self.receiver))
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_reply")])
        XCTAssertTrue(h.sent.contains(.outputAudioBufferClear))
        XCTAssertTrue(h.realtime.remotePlayoutMuted)
    }

    /// While only the phone could play it, a result waits (held, as during a call); once the glasses' audio is back the
    /// speaker is Aster's again and the held create goes.
    func testResultsWaitWhileOnlyThePhoneCouldPlayThem() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.handle(audioEvent: .routeChanged(reason: "oldDeviceUnavailable", snapshot: Self.receiver))
        let before = h.creates.count
        h.tools.requestResponse(reason: "quick_result", instructions: nil)
        h.tick()
        XCTAssertEqual(h.creates.count, before, "never created onto the phone's receiver")
        XCTAssertTrue(h.conversation.toolRouterIsHeld())
        h.conversation.handle(audioEvent: .routeChanged(reason: "newDeviceAvailable", snapshot: Self.glasses))
        XCTAssertFalse(h.realtime.remotePlayoutMuted)
        XCTAssertFalse(h.conversation.toolRouterIsHeld())
        h.tick()
        XCTAssertEqual(h.creates.count, before + 1, "the held create goes once the glasses are back")
        XCTAssertEqual(h.records("speech_output").last?.data["phone_speaker"], .bool(false))
    }

    /// The mute never sticks: if the glasses' route came back without a route-change event reaching the conversation, a
    /// reply's creation reads the live route, finds the glasses, lifts the mute and lets the reply play.
    func testAMissedReturnEventNeverLeavesAsterMuted() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.handle(audioEvent: .routeChanged(reason: "oldDeviceUnavailable", snapshot: Self.receiver))
        XCTAssertTrue(h.realtime.remotePlayoutMuted)
        h.conversation.addOns.liveOutputTypes = { ["BluetoothHFP"] }   // the glasses are back; no event came
        h.server(.responseCreated(responseId: "resp_reply"))
        XCTAssertTrue(h.cancels.isEmpty, "the reply plays on the glasses")
        XCTAssertFalse(h.realtime.remotePlayoutMuted)
        XCTAssertFalse(h.conversation.toolRouterIsHeld())
        XCTAssertEqual(h.records("speech_output").last?.data["reason"]?.stringValue, "live_route")
    }

    /// s1025 r2 fix-up (skeptic should-fix): the controller's own tick reads the live route a second later and lifts a
    /// mute whose return event was missed (with `speechOutputTick` removed from `tick()` every test stayed green).
    func testTheControllersTickLiftsAStuckMute() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.handle(audioEvent: .routeChanged(reason: "oldDeviceUnavailable", snapshot: Self.receiver))
        XCTAssertTrue(h.realtime.remotePlayoutMuted)
        h.conversation.addOns.liveOutputTypes = { ["BluetoothHFP"] }   // the glasses are back; no event came
        h.conversation.debugTickForTests()
        XCTAssertTrue(h.realtime.remotePlayoutMuted, "read at most once a second")
        await h.settle(1.05)
        h.conversation.debugTickForTests()
        XCTAssertFalse(h.realtime.remotePlayoutMuted)
        XCTAssertFalse(h.conversation.toolRouterIsHeld())
        XCTAssertEqual(h.records("speech_output").last?.data["reason"]?.stringValue, "live_route")
    }

    /// The tick's own check lifts a stuck mute too (at most once a second), without waiting for a reply.
    func testTheTickLiftsAStuckMute() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.handle(audioEvent: .routeChanged(reason: "oldDeviceUnavailable", snapshot: Self.receiver))
        h.conversation.addOns.liveOutputTypes = { ["Receiver"] }
        h.conversation.speechOutputTick()
        XCTAssertTrue(h.realtime.remotePlayoutMuted, "still the phone's: still muted")
        h.conversation.addOns.liveOutputTypes = { ["BluetoothHFP"] }
        h.conversation.addOns.phoneSpeakerCheckedAt = nil
        h.conversation.speechOutputTick()
        XCTAssertFalse(h.realtime.remotePlayoutMuted)
    }

    // MARK: s1025 r3 (T3): no earcon on the phone's own receiver or speaker

    /// The speech path's render, standing in for the device: mixes `seconds` of what `mixer` holds into silence.
    private static func render(_ mixer: EarconMixer, seconds: Double) {
        let frames = Int(seconds * mixer.outputRate)
        var out = [Int16](repeating: 0, count: frames)
        let now = ProbeClock.monoNs()
        out.withUnsafeMutableBufferPointer { p in
            _ = mixer.mix(into: p.baseAddress!, frames: frames, channels: 1, speechPeak: nil, nowNs: now, cycleEndNs: now &+ 1)
        }
    }

    private static func earcon(_ h: R2BHarness, _ name: Earcon) -> ProbeRecord? {
        h.records("earcon").last { $0.data["name"]?.stringValue == name.rawValue }
    }

    private static func queued(_ h: R2BHarness, _ name: Earcon) -> [ProbeRecord] {
        h.records("earcon_queued").filter { $0.data["name"]?.stringValue == name.rawValue }
    }

    /// The 24-25 Oct order (4 of 4 route-loss closes played mic-close on the phone): the glasses' audio drops, the output
    /// becomes the phone's receiver, and the route-loss pause closes the mic (`mic_gate {open: false, reason:
    /// interruption}`). Through the real controller and gate with a real AudioCuePlayer on its own mixer (the speech path
    /// running at 16 kHz; nothing renders, so whatever is queued stays counted): the mic-close is never queued, and once
    /// the glasses are back the next Talk's mic-open is.
    func testARouteLossCloseOnThePhonesReceiverPlaysNoEarcon() async {
        let h = R2BHarness()
        defer { h.cleanUp() }
        let mixer = EarconMixer()
        mixer.setOutputRate(16_000)
        let cues = AudioCuePlayer(log: h.log, mixer: mixer)
        var output = ["BluetoothHFP"]
        cues.outputTypes = { output }
        h.conversation.earcons = cues
        h.conversation.micGate = MicGate(track: R2BSilentTrack(), earcons: cues)
        await h.start()   // the Talk: its mic-open plays on the glasses
        XCTAssertEqual(Self.queued(h, .micOpen).count, 1)
        Self.render(mixer, seconds: 0.5)
        await h.wait(seconds: 3) { Self.earcon(h, .micOpen) != nil }
        XCTAssertEqual(Self.earcon(h, .micOpen)?.data["played"], .bool(true))

        output = ["Receiver"]
        h.conversation.addOns.liveOutputTypes = { ["Receiver"] }
        h.conversation.handle(audioEvent: .routeChanged(reason: "oldDeviceUnavailable", snapshot: Self.receiver))
        h.conversation.pausedForRouteLoss = true   // as conv_route_check ok:false does
        h.conversation.pauseMic(cause: .routeLost)
        XCTAssertFalse(h.conversation.gate.isOpen)
        let close = Self.earcon(h, .micClose)
        XCTAssertEqual(close?.data["played"], .bool(false), "the glasses' privacy signal never plays on the phone")
        XCTAssertEqual(close?.data["reason"]?.stringValue, "phone_speaker")
        XCTAssertEqual(close?.data["route"]?.stringValue, "Receiver")
        await h.settle(EarconPairCollapse.window + 0.2)   // past the mic-close's pair-collapse hold
        XCTAssertEqual(mixer.pendingFrames, 0, "nothing queued on the phone's receiver")
        XCTAssertTrue(Self.queued(h, .micClose).isEmpty)

        output = ["BluetoothHFP"]
        h.conversation.addOns.liveOutputTypes = { ["BluetoothHFP"] }
        h.conversation.handle(audioEvent: .routeChanged(reason: "newDeviceAvailable", snapshot: Self.glasses))
        h.conversation.gate.open(.userTalk)   // the next Talk
        XCTAssertTrue(h.conversation.gate.isOpen)
        XCTAssertEqual(Self.queued(h, .micOpen).count, 2, "the glasses are back: the Talk's mic-open is queued")
        XCTAssertEqual(Self.queued(h, .micOpen).last?.data["route"]?.stringValue, "BluetoothHFP")
        XCTAssertGreaterThan(mixer.pendingFrames, 0)
    }

    /// Earcons already in the mixer when the output becomes the phone's are dropped there before they play, privacy ones
    /// included.
    func testEarconsAlreadyQueuedAreDroppedWhenTheOutputBecomesThePhones() async {
        let h = R2BHarness()
        defer { h.cleanUp() }
        let mixer = EarconMixer()
        mixer.setOutputRate(16_000)
        let cues = AudioCuePlayer(log: h.log, mixer: mixer)
        var output = ["BluetoothHFP"]
        cues.outputTypes = { output }
        cues.play(.micOpen)
        cues.play(.result)
        XCTAssertEqual(Self.queued(h, .micOpen).count + Self.queued(h, .result).count, 2)
        XCTAssertGreaterThan(mixer.pendingFrames, 0)
        output = ["Speaker"]
        await h.wait(seconds: 2) { mixer.pendingFrames == 0 && cues.isIdle }
        XCTAssertEqual(mixer.pendingFrames, 0, "dropped before a sample reached the phone's speaker")
        for e in [Earcon.micOpen, .result] {
            XCTAssertEqual(Self.earcon(h, e)?.data["played"], .bool(false), e.rawValue)
            XCTAssertEqual(Self.earcon(h, e)?.data["reason"]?.stringValue, "phone_speaker", e.rawValue)
            XCTAssertEqual(Self.earcon(h, e)?.data["route"]?.stringValue, "Speaker", e.rawValue)
        }
    }

    /// The route can change while an earcon waits (here for the speech path, as at a cold Talk): it is checked again
    /// right before it is mixed and never queued onto the phone's receiver.
    func testAnEarconThatWaitedIsCheckedAgainBeforeItIsMixed() async {
        let h = R2BHarness()
        defer { h.cleanUp() }
        let mixer = EarconMixer()   // no speech path running yet
        let cues = AudioCuePlayer(log: h.log, mixer: mixer)
        var output = ["BluetoothHFP"]
        cues.outputTypes = { output }
        cues.play(.micOpen)
        XCTAssertNil(Self.earcon(h, .micOpen), "it waits for the speech path")
        output = ["Receiver"]
        mixer.setOutputRate(16_000)   // the speech path starts, on the phone's receiver
        await h.wait(seconds: 2) { Self.earcon(h, .micOpen) != nil }
        XCTAssertEqual(Self.earcon(h, .micOpen)?.data["played"], .bool(false))
        XCTAssertEqual(Self.earcon(h, .micOpen)?.data["reason"]?.stringValue, "phone_speaker")
        XCTAssertTrue(Self.queued(h, .micOpen).isEmpty, "never queued onto the phone's receiver")
        XCTAssertEqual(mixer.pendingFrames, 0)
    }

    // MARK: Quality 25 Oct r3 follow-ups (the gone check's should-fix 1 and nit 2)

    /// Should-fix 1: T3 leaves the Diagnostics self-test alone ("Play every earcon" still plays on the phone's own
    /// speaker); that was pinned only in the pure rule. Through a real AudioCuePlayer on its own mixer: all five earcons
    /// are queued on the speaker, the pump leaves them in the mixer, and a checked earcon refused there drops none of
    /// them.
    func testTheDiagnosticsSelfTestStillPlaysOnThePhonesSpeaker() async {
        let h = R2BHarness()
        defer { h.cleanUp() }
        let mixer = EarconMixer()
        mixer.setOutputRate(16_000)
        let cues = AudioCuePlayer(log: h.log, mixer: mixer)
        cues.outputTypes = { ["Speaker"] }
        cues.playSelfTest(spacing: 0.05)
        XCTAssertEqual(h.records("earcon_queued").count, Earcon.allCases.count, "the self-test, as it was")
        await h.settle(0.1)
        XCTAssertGreaterThan(mixer.pendingFrames, 0, "the pump leaves it in the mixer on the phone's speaker")
        cues.play(.ack)
        XCTAssertEqual(Self.earcon(h, .ack)?.data["reason"]?.stringValue, "phone_speaker", "a checked earcon is refused")
        await h.settle(0.1)
        XCTAssertGreaterThan(mixer.pendingFrames, 0, "and drops none of the self-test")
        XCTAssertTrue(h.records("earcon").filter { $0.data["reason"]?.stringValue == "phone_speaker" }
            .allSatisfy { $0.data["name"]?.stringValue == "ack" })
    }

    /// Nit 2: a checked earcon refused on the phone's speaker drops at once what the glasses' route had queued in the
    /// mixer (the pump would drop it a pass later, up to about 25 ms more of it on the phone).
    func testARefusedEarconDropsWhatWasQueuedForTheGlassesAtOnce() async {
        let h = R2BHarness()
        defer { h.cleanUp() }
        let mixer = EarconMixer()
        mixer.setOutputRate(16_000)
        let cues = AudioCuePlayer(log: h.log, mixer: mixer)
        var output = ["BluetoothHFP"]
        cues.outputTypes = { output }
        cues.play(.result)
        XCTAssertGreaterThan(mixer.pendingFrames, 0, "queued on the glasses")
        output = ["Speaker"]
        cues.play(.ack)
        XCTAssertEqual(mixer.pendingFrames, 0, "dropped with the refusal")
        XCTAssertEqual(Self.earcon(h, .result)?.data["reason"]?.stringValue, "phone_speaker")
    }
}
