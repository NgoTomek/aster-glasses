// s1025 r2 (item 2): Aster's own line coming back through the glasses mic as the wearer's turn. 25 Oct (boot
// 7f97f8c2, 11:53:26.906-11:53:30.015): the lens line was audible from 26.906, the glasses mic's speech started at
// 27.133 (during it, 0.23 s in) and was transcribed 2.9 s later as the line's first words; the model then answered its
// own echo. Times from the probe log; synthetic words only. Nothing here is hardware-verified.
//
// s1025 r2 fix-up (skeptic must-fix): round 2's guard also counted speech that started up to 1 s after Aster's audio
// drained, matched against any of Aster's words of the last 8 s, so the wearer's answer to Aster's own question ("The
// Kestrel Rooms." after "Do you want the Kestrel Rooms or the Avonmere Arena?") was dropped as an echo. An echo now has
// the 25 Oct shape only: speech that starts while the reply is audible, within `EchoGuard.onsetWithin` of it becoming
// audible, whose words are the reply's opening words.
//
// s1025 r2 re-check (must-fix): the wearer who asks again just as the reply starts, when the reply opens with the
// question's own words ("When's the next train to York?" over "The next train to York leaves at 18:05…"), was dropped as
// an echo. Words that follow the wearer's own previous line at least as closely as the reply's opening are the wearer
// asking again (`EchoGuard.Verdict.askedAgain`), never an echo.
//
// s1025 r3 (T5): a model reply the server cut at the echo is said once more, as its whole sentences (`EchoResay`): the
// trim and the guards. Synthetic lines.

import XCTest

final class Quality25OctR2EchoTests: XCTestCase {
    private let line = "Lens is off for now; I'll keep talking."

    private func start(at t: Double, audible: Bool = true, audibleFor: Double? = 0.23, playing: String = "",
                       halfDuplex: Bool = false) -> EchoGuard.Start {
        EchoGuard.Start(at: t, asterAudible: audible, audibleFor: audible ? audibleFor : nil, playing: playing,
                        responseId: "resp_line", halfDuplex: halfDuplex)
    }

    func testAstersOwnLineHeardBackIsAnEcho() {
        XCTAssertTrue(EchoGuard.isEcho(transcript: "Lens is off", start: start(at: 27.133, audibleFor: 0.227, playing: line)))
        XCTAssertTrue(EchoGuard.isEcho(transcript: "Lens is off for now.", start: start(at: 27.133, audibleFor: 0.227,
                                                                                         playing: line)))
    }

    /// The skeptic's six answers, given 0.3-0.8 s after Aster's question drained: the wearer's, never an echo (round 2
    /// flagged every one).
    func testAnswersToAstersQuestionAfterItDrainedAreTheWearers() {
        let cases: [(asked: String, answer: String)] = [
            ("Do you want the Kestrel Rooms or the Avonmere Arena?", "The Kestrel Rooms."),
            ("Shall I book the table for seven?", "Yes, book the table for seven."),
            ("The 9:15 showing or the 10:40 one?", "The 9:15 showing."),
            ("Your flight boards at gate B32 at 6:40.", "Gate B32 at 6:40?"),
            ("What time should the alarm go off, 6:30 tomorrow morning?", "6:30 tomorrow morning."),
            ("Should I call Sam Patel on mobile or at work?", "Sam Patel on mobile."),
        ]
        for c in cases {
            let after = start(at: 50, audible: false, playing: c.asked)
            XCTAssertFalse(EchoGuard.isEcho(transcript: c.answer, start: after), "after the drain: \(c.answer)")
        }
    }

    /// Speech that starts more than `onsetWithin` into a reply is a barge-in, even when it repeats the reply's opening
    /// words (the wearer heard them).
    func testABargeInLaterInTheReplyIsTheWearers() {
        let reply = "The Kestrel Rooms is cheaper, at twenty-eight pounds."
        XCTAssertFalse(EchoGuard.isEcho(transcript: "The Kestrel Rooms.", start: start(at: 12, audibleFor: 1.6, playing: reply)))
        XCTAssertTrue(EchoGuard.isEcho(transcript: "The Kestrel Rooms.", start: start(at: 12, audibleFor: 0.4, playing: reply)),
                      "the same words within the onset are the reply's echo")
        // Audible, but its start was not seen: never an echo.
        XCTAssertFalse(EchoGuard.isEcho(transcript: "The Kestrel Rooms.", start: start(at: 12, audibleFor: nil, playing: reply)))
    }

    /// The wearer is never an echo: speech that began with Aster silent, other words over Aster (a real barge-in), a
    /// single word, a name plus a word, or words from the middle of the reply rather than its opening.
    func testTheWearerIsNeverAnEcho() {
        XCTAssertFalse(EchoGuard.isEcho(transcript: "Lens is off", start: start(at: 40, audible: false, playing: line)),
                       "Aster was silent")
        XCTAssertFalse(EchoGuard.isEcho(transcript: "What's the weather tomorrow", start: start(at: 27.1, playing: line)),
                       "a real barge-in")
        XCTAssertFalse(EchoGuard.isEcho(transcript: "Off", start: start(at: 27.1, playing: line)), "one word")
        XCTAssertFalse(EchoGuard.isEcho(transcript: "Aster, stop", start: start(at: 5, playing: "Tap stop to end the timer.")),
                       "the name is not Aster's own word")
        XCTAssertFalse(EchoGuard.isEcho(transcript: "I'll keep talking", start: start(at: 27.1, playing: line)),
                       "the line's last words, not its opening")
    }

    /// A short question that repeats two of Aster's words while Aster speaks ("Platform three?") is the wearer's: an echo
    /// needs three words (25 Oct's was "lens is off"), and they are the reply's opening words.
    func testAShortRepeatOverAsterIsTheWearers() {
        let playing = "The next train leaves at 5:40 from platform three."
        XCTAssertFalse(EchoGuard.isEcho(transcript: "Platform three?", start: start(at: 3, playing: playing)))
        XCTAssertFalse(EchoGuard.isEcho(transcript: "from platform three", start: start(at: 3, playing: playing)),
                       "not the reply's opening words")
        XCTAssertTrue(EchoGuard.isEcho(transcript: "The next train", start: start(at: 3, playing: playing)))
    }

    /// s1025 r2 re-check (must-fix): the wearer asks again just as the reply starts, and the reply opens with the
    /// question's own words. The re-check's eight dropped pairs (synthetic): each repeat was flagged at 27 of 33 likely
    /// timings (speech detected from the reply's first audible edge to 1 s in). Words that follow the wearer's own
    /// previous line at least as closely as the reply's opening are the wearer asking again: never an echo.
    func testTheWearerAskingAgainAsTheReplyStartsIsNeverAnEcho() {
        let pairs: [(asked: String, reply: String)] = [
            ("When's the next train to York?", "The next train to York leaves at 18:05 from platform 4."),
            ("The next train to York?", "The next train to York leaves at 18:05 from platform 4."),
            ("Halden Rue tickets in Manchester?", "Halden Rue tickets in Manchester start at twenty-four pounds."),
            ("Is the Larkspur Hall cheaper?", "The Larkspur Hall is cheaper, from twenty-two pounds."),
            ("Weather in Leeds tomorrow?", "Weather in Leeds tomorrow: 14 degrees and dry."),
            ("Set a timer for ten minutes.", "Setting a timer for ten minutes."),
            ("A timer for ten minutes?", "A timer for ten minutes, starting now."),
            ("Is the Kestrel gig sold out?", "The Kestrel gig isn't sold out yet; tickets from thirty pounds."),
        ]
        // s1025 r2 re-check 2: a repeat that opens with its own words ("When's", "Is the", "Set") is never an echo, even
        // with no previous line (an echo starts where the reply starts); one that opens with the reply's own words still
        // looks like the reply alone, and its previous line tells it apart.
        let ownOpening: Set<String> = ["When's the next train to York?", "Is the Larkspur Hall cheaper?",
                                       "Set a timer for ten minutes.", "Is the Kestrel gig sold out?"]
        for p in pairs {
            for audibleFor in [0.0, 0.3, 0.6, 1.0] {
                let s = start(at: 14, audibleFor: audibleFor, playing: p.reply)
                if ownOpening.contains(p.asked) {
                    XCTAssertFalse(EchoGuard.isEcho(transcript: p.asked, start: s), "its own opening words: \(p.asked)")
                } else {
                    XCTAssertTrue(EchoGuard.isEcho(transcript: p.asked, start: s), "the words alone look like the reply: \(p.asked)")
                }
                XCTAssertFalse(EchoGuard.isEcho(transcript: p.asked, start: s, previousWearer: p.asked), "asked again: \(p.asked)")
                XCTAssertEqual(EchoGuard.verdict(transcript: p.asked, start: s, previousWearer: p.asked), .askedAgain, p.asked)
            }
        }
        // A shorter repeat of a longer question, and a repeat in other small words, are asked again too.
        let train = start(at: 14, audibleFor: 0.4, playing: "The next train to York leaves at 18:05 from platform 4.")
        XCTAssertEqual(EchoGuard.verdict(transcript: "The next train to York?", start: train,
                                         previousWearer: "Aster, when's the next train to York from here?"), .askedAgain)
        XCTAssertEqual(EchoGuard.verdict(transcript: "the next train to York", start: train,
                                         previousWearer: "When is the next train to York?"), .askedAgain)
        // A barge-in that repeats the reply's opening words from the wearer's own question (the reply restated it).
        let cheaper = start(at: 14, audibleFor: 0.5, playing: "The Larkspur Hall is cheaper, from twenty-two pounds.")
        XCTAssertEqual(EchoGuard.verdict(transcript: "The Larkspur Hall?", start: cheaper,
                                         previousWearer: "Which is cheaper, the Larkspur Hall or Northmoor?"), .askedAgain)
    }

    /// s1025 r2 re-check 2 (should-fix): the re-asks the fix-up still dropped (4 of 23 fresh shapes, at 58 of 66 timings
    /// each): digits in the question's transcript and words in the repeat ("Set an alarm for 6:30." then "… six
    /// thirty."), a repeat reworded into the reply's own words, and a repeat whose question transcript had not landed
    /// (no previous line). Words are folded before they are compared with the previous line (digits to number words,
    /// contractions to two words), and an echo starts where the reply starts: a turn that opens with its own words ("Is
    /// the", "When's", "Set") is the wearer's. Never an echo, at every timing within the onset. Synthetic lines.
    func testTheResidualReAsksAreNeverAnEcho() {
        let cases: [(previous: String?, again: String, reply: String)] = [
            ("Set an alarm for 6:30.", "Set an alarm for six thirty.", "Setting an alarm for six thirty."),
            ("Set a timer for 15 minutes.", "A timer for fifteen minutes.", "A timer for fifteen minutes, starting now."),
            ("Is the 6:30 to Leeds on time?", "Is the six thirty to Leeds on time?", "The six thirty to Leeds is on time."),
            ("The 18:05 to York, is it late?", "The eighteen oh five to York?", "The eighteen oh five to York is on time."),
            ("When is the last bus to Otley?", "When's the last bus to Otley?", "The last bus to Otley leaves at 23:10."),
            ("What time does the York train leave?", "When's the next train to York?", "The next train to York leaves at 18:05."),
            (nil, "Is the Halcombe ferry running?", "The Halcombe ferry is running every half hour."),
            (nil, "Is the Fennick bridge closed today?", "The Fennick bridge is closed today until four."),
        ]
        for c in cases {
            for audibleFor in stride(from: 0.0, through: 1.0, by: 0.1) {
                let s = start(at: 14, audibleFor: audibleFor, playing: c.reply)
                XCTAssertNotEqual(EchoGuard.verdict(transcript: c.again, start: s, previousWearer: c.previous), .echo,
                                  "\(c.again) at \(audibleFor) s")
            }
        }
        // Aster's own words heard back are still an echo after a previous line in other forms: the echo holds the reply's
        // words ("Setting"), not the wearer's.
        let timer = start(at: 9, audibleFor: 0.3, playing: "Setting an alarm for six thirty.")
        XCTAssertEqual(EchoGuard.verdict(transcript: "Setting an alarm for six thirty", start: timer,
                                         previousWearer: "Set an alarm for 6:30."), .echo)
        let train = start(at: 9, audibleFor: 0.3, playing: "The next train to York leaves at 18:05 from platform 4.")
        XCTAssertEqual(EchoGuard.verdict(transcript: "The next train to York leaves", start: train,
                                         previousWearer: "When's the next train to York?"), .echo)
        // A reply that opens with fillers: its echo opens at its first real words.
        let fillers = start(at: 9, audibleFor: 0.3, playing: "Okay, so the next train to York leaves at 18:05.")
        XCTAssertEqual(EchoGuard.verdict(transcript: "The next train to York", start: fillers, previousWearer: nil), .echo)
    }

    /// s1025 r2 re-check 2: the controller judges a turn with the wearer's previous line only from this recently (and
    /// never for a phone line with fixed words: Quality25OctR2EchoHostTests).
    func testOnlyARecentPreviousLineCounts() {
        XCTAssertEqual(EchoGuard.previousWithin, 15)
    }

    /// s1025 r3 (re-check 3, should-fix): the question of the wearer's turn right before counts for a minute (a slow
    /// lookup's answer starts 15 s or more after it; the controller's real path: Quality25OctR2EchoHostTests); any other
    /// line for 15 s.
    func testTheTurnBeforesQuestionCountsForAMinute() {
        XCTAssertEqual(EchoGuard.previousTurnWithin, 60)
        XCTAssertTrue(EchoGuard.previousCounts(age: 14.9, turnBefore: false))
        XCTAssertFalse(EchoGuard.previousCounts(age: 15.1, turnBefore: false))
        XCTAssertTrue(EchoGuard.previousCounts(age: 15.1, turnBefore: true))
        XCTAssertTrue(EchoGuard.previousCounts(age: 60, turnBefore: true))
        XCTAssertFalse(EchoGuard.previousCounts(age: 60.1, turnBefore: true))
    }

    /// The forms compared with the wearer's previous line: digits are number words, contractions two words.
    func testWordsAreFoldedBeforeTheyAreCompared() {
        XCTAssertEqual(EchoGuard.folded(ScriptedLineGuard.words("When's the 6:30? It isn't, at 18:05 or 15.", completeOnly: false)),
                       ["when", "is", "the", "six", "thirty", "it", "is", "not", "at", "eighteen", "oh", "five", "or",
                        "fifteen"])
        XCTAssertEqual(EchoGuard.folded(["i'll", "can't", "you're", "24", "100", "2026", "7"]),
                       ["i", "will", "can", "not", "you", "are", "twenty", "four", "one", "hundred", "twenty", "twenty",
                        "six", "seven"])
    }

    /// The 25 Oct echo repeated a phone line the wearer never said: still an echo, whatever the wearer said before; and
    /// Aster's own words heard back are still an echo when the wearer's line shares fewer of them than the reply's opening.
    func testAnEchoIsStillAnEchoAfterAWearerLine() {
        let echo = start(at: 27.133, audibleFor: 0.227, playing: line)
        for previous in [nil, "Aster, pull up my calendar.", "Is the lens working?", "What's on today?"] {
            XCTAssertTrue(EchoGuard.isEcho(transcript: "Lens is off", start: echo, previousWearer: previous), previous ?? "none")
            XCTAssertEqual(EchoGuard.verdict(transcript: "Lens is off for now.", start: echo, previousWearer: previous), .echo)
        }
        let timer = start(at: 9, audibleFor: 0.3, playing: "Setting a timer for ten minutes.")
        XCTAssertEqual(EchoGuard.verdict(transcript: "Setting a timer for ten minutes", start: timer,
                                         previousWearer: "Timer, ten minutes."), .echo, "the wearer never said most of it")
        // Not an echo at all stays the wearer's (never "asked again" either).
        XCTAssertEqual(EchoGuard.verdict(transcript: "What's the weather tomorrow", start: echo, previousWearer: "Lens is off"),
                       .wearer)
        XCTAssertEqual(EchoGuard.verdict(transcript: "Lens is off", start: start(at: 40, audible: false, playing: line),
                                         previousWearer: nil), .wearer, "Aster was silent")
    }

    /// s1025 r3 (re-check 3, should-fix): re-asks whose question the recogniser wrote with an ordinal, a percent sign or
    /// a clock suffix ("the 22nd", "20%", "6pm", "9 a.m.") while the repeat and the reply say them in words were dropped
    /// as Aster's echo at every timing within the onset (the reply opens with the repeat's words). The words compared
    /// with the previous line now hold those forms as said: each repeat is the wearer asking again. Synthetic lines.
    func testReAsksWithOrdinalsPercentsAndClockSuffixesAreAskedAgain() {
        let cases: [(previous: String, again: String, reply: String)] = [
            ("What's on the 22nd of May?", "The twenty second of May?", "The twenty-second of May has one thing on."),
            ("Is the 1st of June a Monday?", "The first of June, a Monday?", "The first of June is a Monday."),
            ("Is the 30th at the Lantern sold out?", "The thirtieth at the Lantern?", "The thirtieth at the Lantern is sold out."),
            ("What's 20% of 45?", "Twenty percent of forty five?", "Twenty percent of forty-five is nine."),
            ("Is the 6pm bus to Ripon running?", "The six p.m. bus to Ripon?", "The six p.m. bus to Ripon is running."),
            ("Is the 9 a.m. boat to Mull on time?", "The nine am boat to Mull?", "The nine am boat to Mull is on time."),
        ]
        for c in cases {
            for audibleFor in stride(from: 0.0, through: 1.0, by: 0.1) {
                let s = start(at: 14, audibleFor: audibleFor, playing: c.reply)
                XCTAssertEqual(EchoGuard.verdict(transcript: c.again, start: s, previousWearer: c.previous), .askedAgain,
                               "\(c.again) at \(audibleFor) s")
            }
        }
        // Aster's own words heard back are still an echo: they hold more of the reply than the question in those forms.
        let may = start(at: 9, audibleFor: 0.3, playing: "The twenty-second of May has one thing on.")
        XCTAssertEqual(EchoGuard.verdict(transcript: "The twenty second of May has one", start: may,
                                         previousWearer: "What's on the 22nd of May?"), .echo)
        // The forms themselves: an ordinal is its spoken words, a clock suffix is "am" / "pm" however it was written.
        XCTAssertEqual(EchoGuard.folded(["22nd", "3rd", "15th", "30th", "21st", "7am", "a", "m", "6", "pm", "100th"]),
                       ["twenty", "second", "third", "fifteenth", "thirtieth", "twenty", "first", "seven", "am", "am",
                        "six", "pm", "100th"])
    }

    /// s1025 r3 (re-check 3, should-fix): 510ca33's opening rule (the turn's first word, fillers skipped, is one of the
    /// reply's first two) lost echoes heard with a misheard first word ("Lenz is off …") or with a short word the
    /// recogniser put in front ("The lens is off …", "I lens is off …"): the lens line's echo was let through and the
    /// model answered Aster's own line, the 25 Oct failure (lens A's probe: 0 of 222 and 0 of 228 caught, against 174 and
    /// 180 before). A first word one edit from the reply's first (both at least 4 letters), or "the", "I", "a" or "it" just
    /// before the reply's first word, opens like the reply too. Synthetic lines.
    func testAnEchoWithAMisheardOrAddedFirstWordIsAnEcho() {
        for heard in ["Lenz is off for now", "Lends is off for now, I'll keep", "Lees is off for now I'll keep talking",
                      "The lens is off for now", "I lens is off for now I'll keep", "It lens is off for now"] {
            for audibleFor in [0.0, 0.2, 0.5, 0.9] {
                XCTAssertEqual(EchoGuard.verdict(transcript: heard, start: start(at: 27, audibleFor: audibleFor, playing: line),
                                                 previousWearer: nil), .echo, "\(heard) at \(audibleFor) s")
            }
        }
        let reply = "Harbour Street car park has forty spaces free."
        let s = start(at: 9, audibleFor: 0.4, playing: reply)
        XCTAssertEqual(EchoGuard.verdict(transcript: "Harbor Street car park has forty", start: s, previousWearer: nil), .echo)
        XCTAssertEqual(EchoGuard.verdict(transcript: "The Harbour Street car park has", start: s, previousWearer: nil), .echo)
        // Still the wearer's: a re-ask that opens with its own words (a short first word is never "one edit away", two
        // edits are not), and the same re-ask with its question as the previous line.
        XCTAssertEqual(EchoGuard.verdict(transcript: "Is the Harbour Street car park full?", start: s, previousWearer: nil),
                       .wearer)
        XCTAssertEqual(EchoGuard.verdict(transcript: "Where's Harbour Street car park?", start: s, previousWearer: nil), .wearer)
        XCTAssertEqual(EchoGuard.verdict(transcript: "The Harbour Street car park?", start: s,
                                         previousWearer: "Is there space at the Harbour Street car park?"), .askedAgain)
    }

    /// s1025 r3 (re-check 3, nit): the recogniser may drop the reply's first word, so an echo may open with its second
    /// ("is off for now" over the lens line). With only the first word allowed, every focused test stayed green.
    func testAnEchoOpeningAtTheRepliesSecondWordIsAnEcho() {
        for heard in ["is off for now", "Is off for now, I'll keep"] {
            XCTAssertEqual(EchoGuard.verdict(transcript: heard, start: start(at: 27, audibleFor: 0.3, playing: line),
                                             previousWearer: nil), .echo, heard)
        }
    }

    /// s1025 r3 fix-up (skeptic, nit): the misheard first word is allowed one edit, never two: "Lass" is two from "Lens"
    /// and "Pottery" two from "Battery", so those turns are the wearer's. With two edits allowed every focused test stayed
    /// green. And the trade 5deead4 made, pinned both ways: a turn that is the reply's opening with "the" in front, and no
    /// recent line holding its words, is judged Aster's echo (it was the wearer's at 05e26eb); with its question in the
    /// window it is the wearer asking again.
    func testAFirstWordTwoEditsFromTheRepliesIsNoEchoOpening() {
        XCTAssertFalse(EchoGuard.oneEditApart("lass", "lens"))
        XCTAssertFalse(EchoGuard.oneEditApart("pottery", "battery"))
        XCTAssertTrue(EchoGuard.oneEditApart("lenz", "lens"))
        for audibleFor in [0.0, 0.3, 0.9] {
            XCTAssertEqual(EchoGuard.verdict(transcript: "Lass is off for now", start: start(at: 27, audibleFor: audibleFor,
                                                                                         playing: line),
                                             previousWearer: nil), .wearer, "two edits at \(audibleFor) s")
            XCTAssertEqual(EchoGuard.verdict(transcript: "Pottery is at forty percent",
                                             start: start(at: 9, audibleFor: audibleFor, playing: "Battery is at forty percent."),
                                             previousWearer: nil), .wearer, "two edits at \(audibleFor) s")
        }
        let market = start(at: 9, audibleFor: 0.4, playing: "Kirkgate market opens at eight tomorrow.")
        XCTAssertEqual(EchoGuard.verdict(transcript: "The Kirkgate market opens at eight?", start: market, previousWearer: nil),
                       .echo, "the trade: no recent line holds its words")
        XCTAssertEqual(EchoGuard.verdict(transcript: "The Kirkgate market opens at eight?", start: market,
                                         previousWearer: "Does the Kirkgate market open at eight?"), .askedAgain)
    }

    /// s1025 r3 fix-up (skeptic, nit): more forms a recogniser writes either way, folded as "%" is: a currency sign ("£15"
    /// / "fifteen pounds"), "°" ("18°" / "eighteen degrees"), "No." ("No. 9" / "number nine"), "per cent", the short forms
    /// Dr / St / Rd, and a clock time in words ("quarter past six" / "6:15", "half six" / "6:30"). Each re-ask was dropped
    /// as Aster's echo at every timing within the onset, its question 0 s old (the reply opens with the repeat's words).
    /// Synthetic lines.
    func testReAsksWithCurrencyDegreesShortFormsAndClockWordsAreAskedAgain() {
        let cases: [(previous: String, again: String, reply: String)] = [
            ("Is the harbour tour £15 a head?", "The harbour tour fifteen pounds a head?",
             "The harbour tour is fifteen pounds a head."),
            ("Is the airport shuttle $20 each way?", "The airport shuttle twenty dollars each way?",
             "The airport shuttle is twenty dollars each way."),
            ("Will it be 18° in Whitby on Sunday?", "Eighteen degrees in Whitby on Sunday?",
             "Eighteen degrees in Whitby on Sunday, and dry."),
            ("How far is No. 9 Brook Street?", "Number nine Brook Street?", "Number nine Brook Street is four minutes away."),
            ("Is it 20 per cent off at Tilly's?", "Twenty percent off at Tilly's?", "Twenty percent off at Tilly's until Sunday."),
            ("Is Dr Okafor's clinic open today?", "Doctor Okafor's clinic open today?",
             "Doctor Okafor's clinic is open today until six."),
            ("Is the St Mary's car park free?", "Saint Mary's car park free?", "Saint Mary's car park is free after six."),
            ("Is the 6:15 to Hull on time?", "The quarter past six to Hull?", "The quarter past six to Hull is on time."),
            ("Is the 6:30 to York running?", "The half six to York?", "The half six to York is running."),
        ]
        for c in cases {
            for audibleFor in stride(from: 0.0, through: 1.0, by: 0.1) {
                let s = start(at: 14, audibleFor: audibleFor, playing: c.reply)
                XCTAssertEqual(EchoGuard.verdict(transcript: c.again, start: s, previousWearer: c.previous), .askedAgain,
                               "\(c.again) at \(audibleFor) s")
            }
        }
        // Aster's own words heard back are still an echo: they hold more of the reply than the question does.
        let tour = start(at: 9, audibleFor: 0.3, playing: "The harbour tour is fifteen pounds a head.")
        XCTAssertEqual(EchoGuard.verdict(transcript: "The harbour tour is fifteen pounds a head", start: tour,
                                         previousWearer: "Is the harbour tour £15 a head?"), .echo)
        // The forms themselves.
        XCTAssertEqual(EchoGuard.spokenForms("£15, $20, 18°C, No. 9, 20 per cent"),
                       ["fifteen", "pounds", "twenty", "dollars", "eighteen", "degrees", "number", "nine", "twenty", "percent"])
        XCTAssertEqual(EchoGuard.spokenForms("Dr Okafor on St Mary's Rd, quarter past six, half past two, quarter to one, half six"),
                       ["dr", "okafor", "on", "st", "mary", "is", "rd", "six", "fifteen", "two", "thirty", "twelve", "forty",
                        "five", "six", "thirty"])
        XCTAssertEqual(EchoGuard.spokenForms("Doctor, Street, Saint, Road, half an hour"),
                       ["dr", "st", "st", "rd", "half", "an", "hour"])
    }

    // MARK: s1025 r3 (T5): a model reply the server cut at Aster's own echo, said once more

    /// A two-sentence train reply (synthetic): 11 words, then 5.
    private let trainReply = "The next train to York leaves at 18:05 from platform 4. It takes about two hours."

    /// The words said again are the whole sentences the reply had generated before the cut: a sentence ends at ".", "!"
    /// or "?" (a closing quote may follow) with a space after it, or at the reply's own end once it had been generated in
    /// full (`complete`). A point at the very end of a reply still being generated ends nothing ("£4." may be "£4.50" cut
    /// short), nor does a number's point, a title's ("Dr."), "No." before a number or an ellipsis. Synthetic lines.
    func testTheResayKeepsOnlyWholeSentences() {
        func whole(_ text: String, complete: Bool = false) -> String? {
            EchoResay.wholeSentences(text, complete: complete)?.text
        }
        let cut = EchoResay.wholeSentences(trainReply + " The one after", complete: false)
        XCTAssertEqual(cut?.text, trainReply, "the third sentence had only started")
        XCTAssertEqual(cut?.sentences, 2)
        XCTAssertEqual(cut?.words, 16)
        // Generated in full: whole to its end, with or without a last mark.
        XCTAssertEqual(whole(trainReply, complete: true), trainReply)
        XCTAssertEqual(EchoResay.wholeSentences(trainReply, complete: true)?.sentences, 2)
        XCTAssertEqual(whole("Lens is off for now; I'll keep talking", complete: true), "Lens is off for now; I'll keep talking")
        // Still being generated: the point at the end may not end the sentence yet.
        XCTAssertEqual(whole(trainReply), "The next train to York leaves at 18:05 from platform 4.")
        XCTAssertNil(whole("The flat white is £4."))
        XCTAssertEqual(whole("The flat white is £4.", complete: true), "The flat white is £4.")
        // A number's point, a title's, "No." before a number and an ellipsis end no sentence; "no." at a sentence's end does.
        XCTAssertEqual(whole("The flat white is £4.50 at the Quay Street cafe. Shall I"),
                       "The flat white is £4.50 at the Quay Street cafe.")
        XCTAssertEqual(whole("Dr. Okafor sees you at nine. Bring"), "Dr. Okafor sees you at nine.")
        XCTAssertNil(whole("Your appointment is with Dr. Okafor"), "a title's point is no sentence's end")
        XCTAssertEqual(whole("Mr. and Mrs. Patel arrive at ten. The"), "Mr. and Mrs. Patel arrive at ten.")
        XCTAssertEqual(whole("Take the No. 9 bus at six. It"), "Take the No. 9 bus at six.")
        XCTAssertEqual(whole("The answer is no. It's shut on Sundays. But"), "The answer is no. It's shut on Sundays.")
        XCTAssertEqual(EchoResay.wholeSentences("The answer is no. It's shut on Sundays. But", complete: false)?.sentences, 2)
        XCTAssertEqual(whole("Try somewhere quieter, e.g. the Quay Street cafe. It"),
                       "Try somewhere quieter, e.g. the Quay Street cafe.")
        XCTAssertNil(whole("Well... it's"), "an ellipsis")
        XCTAssertNil(whole("Well\u{2026} it's"), "an ellipsis")
        XCTAssertEqual(whole("Well... it's running late. About"), "Well... it's running late.")
        XCTAssertEqual(EchoResay.wholeSentences("Well... it's running late. About", complete: false)?.sentences, 1)
        // Questions, exclamations and a closing quote.
        XCTAssertEqual(whole("Do you want the 18:05 or the 18:35? I can"), "Do you want the 18:05 or the 18:35?")
        XCTAssertEqual(whole("That's the last one tonight! The"), "That's the last one tonight!")
        XCTAssertEqual(whole("It's called \"The Harbourside.\" It opens"), "It's called \"The Harbourside.\"")
        // No whole sentence: nothing.
        XCTAssertNil(whole("The next train to York leaves"))
        XCTAssertNil(whole(""))
        XCTAssertNil(whole("\u{2026}", complete: true), "no words")
    }

    /// Quality 25 Oct r3 follow-up (the resay check's nit 3): "a.m." and "p.m." are a word's points. A reply cut while
    /// "It opens at 9 a.m. on Sat" was being generated was said again as "It opens at 9 a.m.", the day lost; it has no
    /// whole sentence yet. Later points still end the sentence they close.
    /// Quality 25 Oct r3 landing fix-up (the turn-taking check's nit 3, its probe SKU1): a time's last point ended no
    /// sentence at all, so "Doors open at 7 p.m. The show ends at" had none and nothing was said again. A point after a
    /// letter-dot-letter run ("a.m", "p.m", "U.K") ends a sentence only before a capital, never before a lower-case word.
    func testATimesPointsEndNoSentence() {
        func whole(_ text: String, complete: Bool = false) -> String? {
            EchoResay.wholeSentences(text, complete: complete)?.text
        }
        XCTAssertNil(whole("It opens at 9 a.m. on Sat"), "never without the day")
        XCTAssertEqual(whole("It opens at 9 a.m. on Saturdays. It"), "It opens at 9 a.m. on Saturdays.")
        XCTAssertEqual(EchoResay.wholeSentences("It opens at 9 a.m. on Saturdays. It", complete: false)?.sentences, 1,
                       "one sentence")
        XCTAssertEqual(whole("The last bus leaves at 11 p.m. from the Corn Exchange. Shall"),
                       "The last bus leaves at 11 p.m. from the Corn Exchange.")
        XCTAssertEqual(whole("It opens at 9 A.M. on Sat. It"), "It opens at 9 A.M. on Sat.")
        XCTAssertEqual(whole("The shop shuts at 6 p.m.", complete: true), "The shop shuts at 6 p.m.", "generated in full")
        XCTAssertEqual(whole("Doors open at 7 p.m. The show ends at"), "Doors open at 7 p.m.", "before a capital")
        XCTAssertEqual(EchoResay.wholeSentences("Doors open at 7 p.m. The show ends at eleven. Bring", complete: false)?.sentences,
                       2, "two sentences")
        XCTAssertNil(whole("Prices in the U.K. are higher this"), "a run's point before a lower-case word ends none")
        XCTAssertEqual(whole("Try somewhere quieter, e.g. Tesco on the corner. It"),
                       "Try somewhere quieter, e.g. Tesco on the corner.", "e.g. still never ends one")
    }

    /// At most `EchoResay.maxWords` (60) words, whole sentences only: the sentence that would pass the cap and every one
    /// after it are left out; a first sentence over the cap leaves nothing.
    func testTheResayIsAtMostSixtyWords() {
        XCTAssertEqual(EchoResay.maxWords, 60)
        func sentence(_ n: Int, _ word: String) -> String {
            (1..<n).map { _ in word }.joined(separator: " ") + " end."
        }
        let forty = sentence(40, "train"), twenty = sentence(20, "platform"), thirty = sentence(30, "ticket")
        XCTAssertEqual(EchoResay.wholeSentences(forty + " " + twenty + " " + thirty, complete: true)?.text, forty + " " + twenty,
                       "exactly 60 words kept")
        XCTAssertEqual(EchoResay.wholeSentences(forty + " " + twenty + " " + thirty, complete: true)?.words, 60)
        XCTAssertEqual(EchoResay.wholeSentences(forty + " " + thirty + " " + twenty, complete: true)?.text, forty,
                       "a sentence past the cap, and the ones after it, are left out")
        XCTAssertNil(EchoResay.wholeSentences(sentence(61, "train") + " " + twenty, complete: true),
                     "a first sentence over the cap")
    }

    /// The guards (`EchoResay.decide`), one at a time: only a model reply (the wearer's, or a delivered result's) that the
    /// server cancelled with turn_detected at this echo's start, with no hold on, no function call, no newer wearer turn
    /// or response since, and a cut at most `EchoResay.cutWithin` (8 s) old, is owed again: its whole sentences, from the
    /// longer of its words at the cut and the words playing at the echo's start.
    func testTheResayGuards() {
        let s = start(at: 14, audibleFor: 0.23, playing: "The next train to York")
        var reply = EchoResay.Reply(responseId: "resp_line")
        reply.transcript = trainReply
        reply.completed = true
        reply.cutAt = 14.001
        func decide(start: EchoGuard.Start? = nil, phoneLine: Bool = false, origin: ResponseOrigin? = .wearerVoice,
                    reply r: EchoResay.Reply? = nil, newerTurn: Bool = false, newerResponse: Bool = false,
                    at t: Double = 17) -> EchoResay.Decision {
            EchoResay.decide(start: start ?? s, phoneLine: phoneLine, origin: origin, reply: r ?? reply, newerTurn: newerTurn,
                             newerResponse: newerResponse, at: t)
        }
        let owed = EchoResay.Decision.owe(text: trainReply, words: 16, sentences: 2)
        XCTAssertEqual(EchoResay.cutWithin, 8)
        XCTAssertEqual(decide(), owed, "the wearer's reply")
        XCTAssertEqual(decide(origin: .wearerText), owed, "a typed turn's reply")
        XCTAssertEqual(decide(phoneLine: true, origin: .phone(reason: "lens_lost")), .skip(.phoneLine), "its own respeak")
        XCTAssertEqual(decide(start: start(at: 14, audibleFor: 0.23, playing: "The next train to York", halfDuplex: true)),
                       .skip(.halfDuplex), "the hold was on: the server did not cut it")
        XCTAssertEqual(decide(origin: .phone(reason: "tool_output")), .skip(.origin), "a phone create with no result")
        XCTAssertEqual(decide(origin: nil), .skip(.origin))
        var delivered = reply
        delivered.delivered = true
        XCTAssertEqual(decide(origin: .phone(reason: "quick_result"), reply: delivered), owed, "a delivered result's reply")
        var notCut = reply
        notCut.cutAt = nil
        XCTAssertEqual(decide(reply: notCut), .skip(.notCut), "not cancelled with turn_detected")
        var cutBefore = reply
        cutBefore.cutAt = 13.9
        XCTAssertEqual(decide(reply: cutBefore), .skip(.notCut), "cut before this echo started")
        XCTAssertEqual(decide(reply: EchoResay.Reply(responseId: "resp_other")), .skip(.notCut), "another response's record")
        var called = reply
        called.hadCall = true
        XCTAssertEqual(decide(reply: called), .skip(.functionCall))
        XCTAssertEqual(decide(newerTurn: true), .skip(.newerTurn))
        XCTAssertEqual(decide(newerResponse: true), .skip(.newerResponse))
        XCTAssertEqual(decide(at: 14.001 + 7.9), owed, "7.9 s after the cut")
        XCTAssertEqual(decide(at: 14.001 + 8.1), .skip(.tooOld))
        var partial = reply
        partial.transcript = "The next train to York leaves at"
        partial.completed = false
        XCTAssertEqual(decide(reply: partial), .skip(.noSentence), "no whole sentence")
        // Still being generated at the cut: only its whole sentences.
        var generating = reply
        generating.transcript = trainReply + " The one after"
        generating.completed = false
        XCTAssertEqual(decide(reply: generating), owed)
        // The words playing at the echo's start, when they hold more than the reply's words at the cut.
        var short = reply
        short.transcript = "The next train"
        short.completed = false
        XCTAssertEqual(decide(start: start(at: 14, audibleFor: 0.23, playing: trainReply + " The one after"), reply: short),
                       owed)
        XCTAssertEqual(decide(start: start(at: 14, audibleFor: 0.23, playing: trainReply), reply: short),
                       .owe(text: "The next train to York leaves at 18:05 from platform 4.", words: 11, sentences: 1),
                       "the playing words never count as generated in full")
    }
}
