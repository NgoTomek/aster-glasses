// Wave 2 cloud bridge (docs/wave2/cloud-bridge-design.md §1.4, §5.7; critique S23; build plan step P5): "stop
// everything" and "resume the machine" as phone-side voice commands. They parse only as whole utterances and only with a
// hands context that allows them; with `.none` (every existing caller) they fall through to the model as today. Pure;
// synthetic utterances. Nothing here has run on the phone or the glasses.

import XCTest

final class VoiceCommandStopEverythingTests: XCTestCase {
    private let machine = HandsCommandContext(stopEverything: true, resumeMachine: true)
    private let stopPhrases = ["stop everything", "stop all jobs", "cancel all jobs", "stop all tasks", "stop the machine",
                               "cancel everything"]
    private let resumePhrases = ["resume the machine", "start the machine again", "machine back on"]

    func testPhrasesParseOnlyWithAHandsContext() {
        for said in stopPhrases {
            XCTAssertEqual(VoiceCommandParser.parse(said, picture: .none, hands: machine), .stopEverything, said)
            XCTAssertNil(VoiceCommandParser.parse(said), "\(said): no hands context, the model hears it as today")
            XCTAssertNil(VoiceCommandParser.parse(said, picture: .none, hands: .none), said)
        }
        for said in resumePhrases {
            XCTAssertEqual(VoiceCommandParser.parse(said, picture: .none, hands: machine), .resumeMachine, said)
            XCTAssertNil(VoiceCommandParser.parse(said), said)
            XCTAssertNil(VoiceCommandParser.parse(said, picture: .none, hands: .none), said)
        }
        // Spoken forms: the name, punctuation, capitals and politeness are ignored, as for every phone command.
        for said in ["Aster, stop everything!", "Stop everything.", "Hey Aster, cancel all jobs please",
                     "STOP THE MACHINE", "stop everything now"] {
            XCTAssertEqual(VoiceCommandParser.parse(said, picture: .none, hands: machine), .stopEverything, said)
        }
        XCTAssertEqual(VoiceCommandParser.parse("Aster, resume the machine.", picture: .none, hands: machine), .resumeMachine)
        // Each flag allows only its own command: resume is offered only while the machine is stopped.
        let stopOnly = HandsCommandContext(stopEverything: true, resumeMachine: false)
        XCTAssertEqual(VoiceCommandParser.parse("stop everything", picture: .none, hands: stopOnly), .stopEverything)
        XCTAssertNil(VoiceCommandParser.parse("resume the machine", picture: .none, hands: stopOnly))
        let resumeOnly = HandsCommandContext(stopEverything: false, resumeMachine: true)
        XCTAssertNil(VoiceCommandParser.parse("stop everything", picture: .none, hands: resumeOnly))
        XCTAssertEqual(VoiceCommandParser.parse("machine back on", picture: .none, hands: resumeOnly), .resumeMachine)
        XCTAssertEqual(HandsCommandContext.none, HandsCommandContext())
        // A picture on the lens changes nothing for them.
        let picture = PictureCommandContext(pictureUp: true, cardUp: true, zoomed: true, magnifier: true)
        XCTAssertEqual(VoiceCommandParser.parse("stop everything", picture: picture, hands: machine), .stopEverything)
    }

    func testStopFamilyUnchanged() {
        let expected: [(String, VoiceCommand)] = [("stop", .stop), ("stop talking", .stop), ("quiet", .stop),
                                                  ("never mind", .stop), ("stop aster", .endAster),
                                                  ("cancel that", .cancelTool), ("cancel", .cancelTool),
                                                  ("stop the search", .cancelTool), ("pause", .pause)]
        for (said, command) in expected {
            XCTAssertEqual(VoiceCommandParser.parse(said), command, said)
            XCTAssertEqual(VoiceCommandParser.parse(said, picture: .none, hands: machine), command, "\(said) with hands on")
        }
    }

    func testInsideASentenceDoesNotParse() {
        for said in ["I should stop everything and go", "can we stop everything at the office tomorrow",
                     "did you resume the machine at the gym", "they had to cancel everything because of rain",
                     "stop everything you're doing and tell me the time"] {
            XCTAssertNil(VoiceCommandParser.parse(said, picture: .none, hands: machine), said)
            XCTAssertNil(VoiceCommandParser.parse(said), said)
        }
    }

    func testResumeNeedsAnAddressedTurn() {
        let standard = AddressingPolicy(strict: false)
        XCTAssertFalse(standard.commandAllowed(.resumeMachine, addressed: false, text: "resume the machine"),
                       "side talk never resumes the machine (crit S23)")
        XCTAssertTrue(standard.commandAllowed(.resumeMachine, addressed: true, text: "resume the machine"))
        XCTAssertTrue(standard.commandAllowed(.resumeMachine, addressed: false, text: "Aster, resume the machine"))
        let strict = AddressingPolicy(strict: true)
        XCTAssertFalse(strict.commandAllowed(.resumeMachine, addressed: true, text: "resume the machine"))
        XCTAssertTrue(strict.commandAllowed(.resumeMachine, addressed: true, text: "Aster, resume the machine"))
        // Stop everything follows the same addressed rule (the model's stop_everything tool and the Jobs button remain).
        XCTAssertFalse(standard.commandAllowed(.stopEverything, addressed: false, text: "stop everything"))
        XCTAssertTrue(standard.commandAllowed(.stopEverything, addressed: true, text: "stop everything"))
        XCTAssertTrue(standard.commandAllowed(.stopEverything, addressed: false, text: "Aster, stop everything"))
    }
}
