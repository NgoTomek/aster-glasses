// s1025 r2 (item 4): Aster never talks through the phone. 25 Oct (boot 89ce5b9e, 11:58:34.9-11:58:45.1): the glasses'
// HFP dropped 0.36 s after the lens line's create went out; its response was created on the new route and played 8 s
// on the phone's receiver, against the glasses-only rule. Port types as AVAudioSession names them; no device names.
// Nothing here is hardware-verified.

import XCTest

final class Quality25OctR2ReceiverTests: XCTestCase {
    func testThePhonesOwnSpeakersAreNeverAstersVoice() {
        XCTAssertTrue(GlassesOnlyRoute.phoneSpeaker(outputTypes: ["Receiver"]), "25 Oct 11:58:37: the receiver")
        XCTAssertTrue(GlassesOnlyRoute.phoneSpeaker(outputTypes: ["Speaker"]))
        XCTAssertFalse(GlassesOnlyRoute.phoneSpeaker(outputTypes: ["BluetoothHFP"]), "the glasses")
        XCTAssertFalse(GlassesOnlyRoute.phoneSpeaker(outputTypes: ["BluetoothA2DPOutput"]), "C2: the glasses' A2DP")
        XCTAssertFalse(GlassesOnlyRoute.phoneSpeaker(outputTypes: ["BluetoothLE"]))
        XCTAssertFalse(GlassesOnlyRoute.phoneSpeaker(outputTypes: []), "no output: nothing plays anyway")
    }

    /// s1025 r3 (T3): no earcon is mixed while the live output is the phone's own receiver or speaker, mic-open and
    /// mic-close included: they are the glasses' privacy signal, and the phone is not the glasses. 24-25 Oct: all 4
    /// route-loss closes played mic-close on the phone (3 on the receiver, 1 on the speaker). The Diagnostics self-test
    /// (unchecked) is left as it was.
    func testNoEarconIsMixedOnThePhonesOwnReceiverOrSpeaker() {
        for e in Earcon.allCases {
            XCTAssertFalse(EarconPolicy.mayMix(e, outputTypes: ["Receiver"]), "\(e.rawValue) on the receiver")
            XCTAssertFalse(EarconPolicy.mayMix(e, outputTypes: ["Speaker"]), "\(e.rawValue) on the speaker")
            XCTAssertTrue(EarconPolicy.mayMix(e, outputTypes: ["BluetoothHFP"]), "\(e.rawValue) on the glasses")
            XCTAssertTrue(EarconPolicy.mayMix(e, outputTypes: ["BluetoothA2DPOutput"]), "C2: the glasses' A2DP")
            XCTAssertTrue(EarconPolicy.mayMix(e, outputTypes: []), "no output: nothing plays anyway")
            XCTAssertTrue(EarconPolicy.mayMix(e, outputTypes: ["Receiver"], checked: false), "the self-test, as it was")
        }
    }

    /// s1025 r3 (T3): the phone-speaker drop takes every queued earcon out of the mixer at once, privacy ones included
    /// (the barge-in drop keeps mic-open and mic-close), and the speech path keeps running.
    func testThePhoneSpeakerDropTakesEveryQueuedEarconPrivacyOnesIncluded() {
        let m = EarconMixer()
        m.setOutputRate(16_000)
        let tokens = [Earcon.ack, .micOpen, .micClose].compactMap {
            m.enqueue([Float](repeating: 0.1, count: 100), sampleRate: 16_000, earcon: $0)
        }
        XCTAssertEqual(tokens.count, 3)
        XCTAssertEqual(Set(m.dropAll()), Set(tokens))
        XCTAssertEqual(m.pendingFrames, 0, "nothing is left to mix")
        let done = m.drainCompleted()
        XCTAssertEqual(Set(done.map(\.token)), Set(tokens))
        XCTAssertEqual(done.map(\.dropped), [true, true, true])
        XCTAssertEqual(m.outputRate, 16_000, "the speech path still runs")
        XCTAssertTrue(m.dropAll().isEmpty, "nothing left to drop")
        XCTAssertNotNil(m.enqueue([0.1], sampleRate: 16_000, earcon: .micOpen), "the slots are free again")
    }
}
