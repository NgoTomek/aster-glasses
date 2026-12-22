// s1025 r2 (item 7): the glasses disconnect and do not come back (89ce5b9e 11:59:08); the phone says so once per
// disconnect, after 20 s. Times from the probe log (seconds); no ids. Nothing here is hardware-verified.

import XCTest

final class Quality25OctR2GlassesGoneTests: XCTestCase {
    func testGlassesThatStayAwayAreNoticedOnceAfterTwentySeconds() {
        var w = GlassesGoneWatch()
        w.linkChanged(connected: false, now: 100)
        XCTAssertFalse(w.due(now: 119.9))
        XCTAssertTrue(w.due(now: 120))
        w.noteNoticed()
        XCTAssertFalse(w.due(now: 200), "once per disconnect")
        w.linkChanged(connected: true, now: 210)
        XCTAssertFalse(w.due(now: 240))
        w.linkChanged(connected: false, now: 300)
        XCTAssertTrue(w.due(now: 320), "a new disconnect is a new episode")
    }

    /// The same log's clean return (link down 14.3 s) is never noticed; a repeated "down" keeps the first time.
    func testTheCleanReturnIsNeverNoticedAndTheFirstDropCounts() {
        var clean = GlassesGoneWatch()
        clean.linkChanged(connected: false, now: 0)
        XCTAssertFalse(clean.due(now: 14.2))
        clean.linkChanged(connected: true, now: 14.3)
        XCTAssertFalse(clean.due(now: 40))
        var repeated = GlassesGoneWatch()
        repeated.linkChanged(connected: false, now: 0)
        repeated.linkChanged(connected: false, now: 5)
        XCTAssertTrue(repeated.due(now: 20))
    }

    func testThePhoneTextSaysWhatToDo() {
        XCTAssertEqual(GlassesGoneWatch.phoneText, "Glasses disconnected. Fold and unfold them to reconnect.")
        XCTAssertEqual(GlassesGoneWatch.noticeAfter, 20)
    }

    // MARK: s1025 r3 (T2): only when the glasses are really gone

    /// Only the lens link is down while the glasses' own audio stays up: never told while it stays up (05e26eb's rule
    /// told it 20 s after the drop); once the audio goes, the wait counts from that edge, the later of the two.
    func testWithTheGlassesAudioUpTheWaitStartsWhenItGoes() {
        var w = GlassesGoneWatch()
        w.audioChanged(up: true, now: 90)
        w.linkChanged(connected: false, now: 100)
        XCTAssertEqual(w.verdict(now: 119.9), .wait)
        XCTAssertEqual(w.verdict(now: 120), .skip(.audioUp), "05e26eb's rule would have told it now")
        XCTAssertFalse(w.due(now: 200))
        w.audioChanged(up: false, now: 210)
        XCTAssertEqual(w.verdict(now: 229.9), .wait, "counted from the audio's edge")
        XCTAssertEqual(w.verdict(now: 230), .notice)
        w.noteNoticed()
        XCTAssertEqual(w.verdict(now: 300), .wait, "once per disconnect")
    }

    /// The audio went first (or was never up, as on the simulator): counted from the drop, the later edge.
    func testTheAudioGoneBeforeTheDropCountsFromTheDrop() {
        var w = GlassesGoneWatch()
        w.audioChanged(up: true, now: 0)
        w.audioChanged(up: false, now: 50)
        w.linkChanged(connected: false, now: 100)
        XCTAssertFalse(w.due(now: 119.9))
        XCTAssertTrue(w.due(now: 120))
    }

    /// "The glasses' audio" is a Bluetooth HFP port with a glasses name in the live route; earbuds (C5), the glasses'
    /// A2DP and the phone's own ports are not.
    func testOnlyAGlassesNamedHFPPortIsTheGlassesAudio() {
        XCTAssertTrue(GlassesGoneWatch.glassesAudioUp(ports: [(type: "BluetoothHFP", name: "Ray-Ban Display Test")]))
        XCTAssertTrue(GlassesGoneWatch.glassesAudioUp(ports: [(type: "MicrophoneBuiltIn", name: "Test Microphone"),
                                                             (type: "BluetoothHFP", name: "Ray-Ban Display Test")]))
        XCTAssertFalse(GlassesGoneWatch.glassesAudioUp(ports: [(type: "BluetoothHFP", name: "Test Earbuds")]), "C5")
        XCTAssertFalse(GlassesGoneWatch.glassesAudioUp(ports: [(type: "BluetoothA2DPOutput", name: "Ray-Ban Display Test")]))
        XCTAssertFalse(GlassesGoneWatch.glassesAudioUp(ports: [(type: "MicrophoneBuiltIn", name: "Test Microphone"),
                                                              (type: "Receiver", name: "Test Receiver")]))
        XCTAssertFalse(GlassesGoneWatch.glassesAudioUp(ports: []))
    }

    /// The don read doffed at the drop: the wearer took them off (25 Oct 11:53:25.4 and 11:59:08.3, the don doffed 3.9 s
    /// and 0.6 s before). Never told, even with the audio gone; the next disconnect with the glasses worn is.
    func testADropWithTheDonDoffedIsNeverTold() {
        var w = GlassesGoneWatch()
        w.linkChanged(connected: true, now: 0, don: "donned")
        w.linkChanged(connected: true, now: 96.1, don: "doffed")
        w.linkChanged(connected: false, now: 100)
        XCTAssertTrue(w.doffedAtDrop, "the last don reading counts")
        XCTAssertEqual(w.verdict(now: 120), .skip(.doffed))
        XCTAssertFalse(w.due(now: 1000))
        w.linkChanged(connected: false, now: 1001, don: "donned")
        XCTAssertTrue(w.doffedAtDrop, "only the don at the drop counts")
        w.linkChanged(connected: true, now: 1100, don: "donned")
        w.linkChanged(connected: false, now: 1200, don: "donned")
        XCTAssertFalse(w.doffedAtDrop)
        XCTAssertTrue(w.due(now: 1220))
        var doffedDrop = GlassesGoneWatch()
        doffedDrop.linkChanged(connected: false, now: 0, don: "doffed")
        XCTAssertEqual(doffedDrop.verdict(now: 20), .skip(.doffed), "the drop's own report says doffed")
    }

    /// Never while the wearer's own pause holds. The wearer's pauses: pinch, voice, phone, Live Activity, Shortcut, a
    /// temple tap, the doff pause; not a call, Siri, other audio, a lost route or a lost mic.
    func testWhileTheWearersPauseHoldsNothingIsTold() {
        var w = GlassesGoneWatch()
        w.linkChanged(connected: false, now: 100)
        XCTAssertEqual(w.verdict(now: 119.9, paused: true), .wait)
        XCTAssertEqual(w.verdict(now: 120, paused: true), .skip(.paused))
        XCTAssertFalse(w.due(now: 500, paused: true))
        XCTAssertEqual(GlassesGoneWatch.wearerPauses,
                       [.userPinch, .userVoice, .phone, .liveActivity, .intent, .systemSession, .doff])
        XCTAssertEqual(Set(PauseCause.allCases).subtracting(GlassesGoneWatch.wearerPauses),
                       [.call, .siri, .audioInterruption, .routeLost, .micLost])
    }

    /// A disconnect logs at most one skip; the link back starts a new episode.
    func testASkipIsLoggedOncePerDisconnect() {
        var w = GlassesGoneWatch()
        w.audioChanged(up: true, now: 0)
        w.linkChanged(connected: false, now: 0)
        XCTAssertFalse(w.skipLogged)
        w.noteSkipLogged()
        XCTAssertTrue(w.skipLogged)
        w.linkChanged(connected: false, now: 5)
        XCTAssertTrue(w.skipLogged, "repeated reports keep the episode")
        w.linkChanged(connected: true, now: 10)
        XCTAssertFalse(w.skipLogged)
    }
}
