// Next phone build, the w2-cloud-bridge merge (int-next-3): the machine's phone lines (HandsVoice) meet s1025 r2's
// stale-line guard (`ScriptedLineGuard.repeats`, item 1). "On it." is two words, both stopwords, and it goes stale as
// soon as its job ends (HandsCoordinator's cause). The guard read any later reply with "on" then "it" in its first words
// as that line said again, and cut it: "I'm on it", "Based on it, …", the model's own "On it." for the next job. A line
// with no content word is never counted as said again, as r2's `ScriptedLineGuard.verdict` already treats such a line.
// And the echo guard's opening rule needs three words and a content word, so the machine's two-word lines heard back
// were answered as the wearer's: `EchoGuard.shortLineHeardBack` catches them heard back whole. int-next-3 fix-up
// (skeptic should-fix): so is the model's own "On it.", the usual one (`EchoGuard.modelAckHeardBack`).
// Pure. Synthetic words only. Nothing here is hardware-verified.

import XCTest

final class MachineLineMergeTests: XCTestCase {
    /// "On it." has no content word, so no reply is ever read as that line said again (its job ended), whatever it
    /// says around "on it".
    func testOnItIsNeverReadAsAStaleLineSaidAgain() {
        let line = HandsVoice.ackLine
        XCTAssertTrue(ScriptedLineGuard.contentWords(ScriptedLineGuard.words(line, completeOnly: false)).isEmpty)
        for spoken in ["I'm on it, checking the trains now. ", "Sure, I'm on it. ", "On it. ",
                       "Based on it, the cheapest is £84. ", "It's on, it starts at eight. ",
                       "I'll keep an eye on it for you. "] {
            XCTAssertFalse(ScriptedLineGuard.repeats(line: line, spoken: spoken), spoken)
        }
    }

    /// Every line with a content word keeps the rule: the machine's longer lines, the 25 Oct lens line and a short line
    /// said whole are still caught, and other words are not.
    func testLinesWithContentWordsAreStillCaughtWhenSaidAgain() {
        XCTAssertTrue(ScriptedLineGuard.repeats(line: HandsVoice.phoneOKLine, spoken: "Your machine needs an OK on your phone. "))
        XCTAssertTrue(ScriptedLineGuard.repeats(line: HandsVoice.phoneQuestionLine,
                                                spoken: "Your machine has a question on your phone. "))
        XCTAssertTrue(ScriptedLineGuard.repeats(line: HandsVoice.stoppedLine, spoken: "Stopped everything. "))
        XCTAssertTrue(ScriptedLineGuard.repeats(line: "Lens is off for now; I'll keep talking.",
                                                spoken: "Lens is off for now; I'll keep talking. "))
        XCTAssertTrue(ScriptedLineGuard.repeats(line: "I lost the mic.", spoken: "I lost the mic. "))
        XCTAssertFalse(ScriptedLineGuard.repeats(line: HandsVoice.phoneOKLine, spoken: "The cheapest is £84 on Ryanair. "))
        XCTAssertFalse(ScriptedLineGuard.repeats(line: HandsVoice.stoppedLine, spoken: "Everything stopped at the station. "))
    }

    // MARK: EchoGuard.shortLineHeardBack (MachineLineMergeHostTests has the controller's path)

    private func start(audible: Bool = true, audibleFor: Double? = 0.23, playing: String) -> EchoGuard.Start {
        EchoGuard.Start(at: 10, asterAudible: audible, audibleFor: audible ? audibleFor : nil, playing: playing,
                        responseId: "resp_line", halfDuplex: false)
    }

    /// A two-word phone line heard back whole as it starts is its echo; other or fewer words, a turn that starts when
    /// Aster is silent or more than `onsetWithin` into the line, and a line long enough for the opening rule are not.
    func testAShortPhoneLineIsItsEchoOnlyWhenHeardBackWholeAsItStarts() {
        for line in [HandsVoice.ackLine, HandsVoice.stoppedLine] {
            XCTAssertTrue(EchoGuard.shortLineHeardBack(transcript: line, line: line, start: start(playing: line)), line)
            XCTAssertTrue(EchoGuard.shortLineHeardBack(transcript: line.lowercased().replacingOccurrences(of: ".", with: ""),
                                                       line: line, start: start(playing: line)), line)
            XCTAssertFalse(EchoGuard.shortLineHeardBack(transcript: "Which one?", line: line, start: start(playing: line)))
            XCTAssertFalse(EchoGuard.shortLineHeardBack(transcript: line + " Thanks.", line: line, start: start(playing: line)))
            XCTAssertFalse(EchoGuard.shortLineHeardBack(transcript: line, line: line,
                                                        start: start(audible: false, playing: line)), "Aster silent")
            let late = start(audibleFor: EchoGuard.onsetWithin + 0.5, playing: line)
            XCTAssertFalse(EchoGuard.shortLineHeardBack(transcript: line, line: line, start: late), "too far into the line")
        }
        XCTAssertFalse(EchoGuard.shortLineHeardBack(transcript: "On", line: HandsVoice.ackLine,
                                                    start: start(playing: HandsVoice.ackLine)), "part of it")
        XCTAssertFalse(EchoGuard.shortLineHeardBack(transcript: HandsVoice.resumedLine, line: HandsVoice.resumedLine,
                                                    start: start(playing: HandsVoice.resumedLine)),
                       "a line of three words or more is the opening rule's")
    }

    // MARK: EchoGuard.modelAckHeardBack (int-next-3 fix-up; MachineLineMergeHostTests has the controller's path)

    /// The model's own "On it." (its preamble before do_task, design §1.10; the phone says its own only when that reply
    /// had no audio) heard back whole as the reply that opens with it starts is its echo, as the phone's own line is.
    /// Never other or more words, part of it, Aster silent, more than `onsetWithin` into the reply, or a reply that does
    /// not open with it (or whose words had not come yet).
    func testTheModelsOwnOnItHeardBackWholeAsItStartsIsItsEcho() {
        for playing in [HandsVoice.ackLine, "On it", "On it, checking the fares now."] {
            XCTAssertTrue(EchoGuard.modelAckHeardBack(transcript: HandsVoice.ackLine, start: start(playing: playing)), playing)
            XCTAssertTrue(EchoGuard.modelAckHeardBack(transcript: "on it", start: start(playing: playing)), playing)
        }
        let ack = start(playing: HandsVoice.ackLine)
        XCTAssertFalse(EchoGuard.modelAckHeardBack(transcript: "Which one?", start: ack))
        XCTAssertFalse(EchoGuard.modelAckHeardBack(transcript: "On it, thanks.", start: ack))
        XCTAssertFalse(EchoGuard.modelAckHeardBack(transcript: "On", start: ack), "part of it")
        XCTAssertFalse(EchoGuard.modelAckHeardBack(transcript: HandsVoice.ackLine,
                                                   start: start(audible: false, playing: HandsVoice.ackLine)), "Aster silent")
        let late = start(audibleFor: EchoGuard.onsetWithin + 0.5, playing: HandsVoice.ackLine)
        XCTAssertFalse(EchoGuard.modelAckHeardBack(transcript: HandsVoice.ackLine, start: late), "too far into the reply")
        for playing in ["Got it, the cheapest is £84.", ""] {
            XCTAssertFalse(EchoGuard.modelAckHeardBack(transcript: HandsVoice.ackLine, start: start(playing: playing)),
                           "a reply that does not open with it: \"\(playing)\"")
        }
    }

    /// Only that line: other short words heard back whole over a short model reply stay the wearer's, as s1025 has them
    /// (a two-word repeat over Aster, "Platform three?", is far more likely his question).
    func testOtherShortModelRepliesHeardBackStayTheWearers() {
        for (playing, heard) in [("Platform three.", "Platform three?"), ("Done.", "Done?")] {
            let s = start(playing: playing)
            XCTAssertFalse(EchoGuard.modelAckHeardBack(transcript: heard, start: s), heard)
            XCTAssertEqual(EchoGuard.verdict(transcript: heard, start: s, previousWearer: nil), .wearer, heard)
        }
    }
}
