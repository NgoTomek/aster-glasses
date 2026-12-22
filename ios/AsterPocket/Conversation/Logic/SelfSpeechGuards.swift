// s1025 r2 (25 Oct glasses test, boot 7f97f8c2): Aster's own speech coming back as the wearer's turn.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). ConversationController drives these from the server's
// VAD events and the mic gate (ConversationController+Events.swift).
//
// - `ServerSpeechWindow` (item 1): a server VAD segment opened at 11:53:30.547 (Aster's own echo) never stopped before
//   the mic closed (11:53:33.179, routeLost). When the mic reopened (11:54:11.130) the server sent speech_stopped for a
//   new item with no speech_started, no commit and no transcript, and created a response: the model repeated the
//   phone's stale lens line ("Lens is off for now; I'll keep talking.") with the lens back since 11:54:04.
// - `ScriptedLineGuard.repeats` (item 1): a reply that repeats a phone line whose cause is gone is cut.
// Every threshold here is a design value [M]. Nothing here is hardware-verified.

import Foundation

/// The server's VAD segment across the phone's mic gate (item 1). A speech_stopped whose speech_started came before the
/// gate last closed, with no speech_started since it reopened, is a phantom: the audio it would end was cleared at the
/// close, and the turn it ends has no words.
struct ServerSpeechWindow: Equatable, Sendable {
    /// A speech_started without its speech_stopped yet (whatever the gate).
    private(set) var segmentOpen = false
    /// The gate last closed while a segment was open.
    private(set) var openAtClose = false
    /// A speech_started arrived since the gate last opened.
    private(set) var startedInWindow = false

    /// A response created this long after a phantom speech_stopped is the phantom's own [M] (25 Oct: 5 ms).
    static let responseWithin: Double = 3

    /// A phantom speech_stopped waiting for the response the server creates for it.
    struct Phantom: Equatable, Sendable {
        let at: Double
        /// `input_audio_buffer.committed` arrived since: the server turned audio into an item.
        var committed: Bool
    }

    init() {}

    mutating func gateOpened() {
        startedInWindow = false
    }

    mutating func gateClosed() {
        openAtClose = segmentOpen
    }

    mutating func speechStarted(gateOpen: Bool) {
        segmentOpen = true
        if gateOpen {
            startedInWindow = true
        } else {
            // A start reported while the mic is closed belongs to the closed stretch, as one open at the close does.
            openAtClose = true
        }
    }

    /// True when this speech_stopped is a phantom: the gate is open, no speech_started came since it opened, and a
    /// segment was open when it last closed. One phantom per close.
    /// S1034 (27 Oct finding 2, 13:25:10): also while the gate is still closed by the wearer's own pause
    /// (`wearerPaused`), for a segment open at the close: the pause cleared its audio, and the reply the server creates
    /// for it would play with the mic off, where the wearer's voice cannot cut it.
    mutating func speechStopped(gateOpen: Bool, wearerPaused: Bool = false) -> Bool {
        let phantom = openAtClose && (gateOpen ? !startedInWindow : wearerPaused)
        segmentOpen = false
        if phantom { openAtClose = false }
        return phantom
    }

    /// The response the server created after a phantom speech_stopped is cancelled, unless the server committed audio
    /// for it in between (then the wearer may have spoken across the reopen: the turn is kept).
    static func cancelsResponse(stoppedAt: Double, committed: Bool, now: Double) -> Bool {
        let after = now - stoppedAt
        return !committed && after >= 0 && after <= responseWithin
    }
}

extension ScriptedLineGuard {
    /// Share of a line's words a reply must repeat, in order, to count as the line said again [M].
    static let repeatShare = 0.75
    /// Fewest of the line's words a repeat must say (a short line is repeated whole) [M].
    static let repeatMinWords = 4

    /// The reply so far says the phone line again (item 1): its first words carry at least `repeatShare` of the line's
    /// words in order (at least `repeatMinWords`, or the whole line when it is shorter), two of them content words.
    /// Next phone build (w2-cloud-bridge merge): never a line with no content word (the machine's "On it."): ordinary
    /// words say it ("I'm on it", "Based on it, …"), so it is never told apart; `verdict` already treats such a line so.
    static func repeats(line: String, spoken: String) -> Bool {
        let lineWords = words(line, completeOnly: false)
        guard !lineWords.isEmpty, !contentWords(lineWords).isEmpty else { return false }
        let said = Array(words(spoken, completeOnly: true).prefix(lineWords.count + extraWords))
        let need = lineWords.count <= repeatMinWords
            ? lineWords.count
            : max(repeatMinWords, Int((Double(lineWords.count) * repeatShare).rounded(.up)))
        guard said.count >= need else { return false }
        let common = WordRuns.common(lineWords, said)
        guard common.count >= need else { return false }
        return contentWords(common).count >= min(2, contentWords(lineWords).count)
    }
}

/// Aster's own speech heard back through the glasses mic and transcribed as the wearer (item 2). 25 Oct 11:53:26.906:
/// the lens line became audible, the glasses mic's speech started 0.23 s later and its transcript (2.9 s after) was the
/// line's first words; the server's VAD had already cut the line at speech_started (its interrupt), and the model then
/// answered the echo.
///
/// s1025 r2 fix-up (skeptic must-fix): round 2 also counted speech that started up to 1 s after Aster's audio drained,
/// matched in order against any of Aster's words of the last 8 s, so the wearer's answer to Aster's own question ("The
/// Kestrel Rooms." after "…the Kestrel Rooms or the Avonmere Arena?", "Yes, book the table for seven.") was dropped as
/// an echo and voice barge-in went off for 30 s. An echo now has the 25 Oct shape only: the speech starts while the reply
/// is audible (the player's playout signal, which keeps a 350 ms tail after the last sample, 400 ms on the stock device:
/// no slack is added on top of it), within `onsetWithin` of the reply becoming audible, and its words are the reply's
/// opening words. Replayed over the 22-25 Oct logs (118 wearer turns): it flags the 11:53:27 echo and nothing else.
///
/// s1025 r2 re-check (must-fix): the wearer who asks again just as the reply starts, when the reply opens with the
/// question's own words ("When's the next train to York?" over "The next train to York leaves at 18:05…", "Set a timer
/// for ten minutes." over "Setting a timer for ten minutes."), was still dropped (8 of 15 synthetic pairs, at 27 of 33
/// likely timings each): the server had already cut the reply at the repeat's speech_started, and the answer to the
/// repeat was cancelled, so the wearer heard half a second of Aster and then silence. Words that follow, in order, the
/// wearer's own previous line at least as closely as the reply's opening are the wearer asking again (`askedAgain`),
/// never an echo; the 25 Oct echo repeated a phone line the wearer never said. The controller lets such a line through
/// once running: an echo of a reply that restates the wearer's words cannot loop.
///
/// s1025 r2 re-check 2 (should-fix): 4 of 23 fresh re-asks were still dropped, at 58 of 66 timings each: digits in the
/// question's transcript and words in the repeat ("Set an alarm for 6:30." then "Set an alarm for six thirty." over
/// "Setting an alarm for six thirty."), a repeat reworded into the reply's own words ("When's the next train to
/// York?" after "What time does the York train leave?"), and repeats whose question transcript had not landed yet.
/// The words compared with the previous line are folded first (`folded`: digits to number words, contractions to two
/// words), and an echo starts where the reply starts (`opensLikeTheReply`): a turn whose first word (fillers skipped)
/// is not one of the reply's first two is the wearer's ("Is the …", "When's …", "Set …"). The 25 Oct echo ("Lens is
/// off" over "Lens is off for now; …") opens with the reply's first word.
///
/// s1025 r3 (re-check 3, should-fix): 510ca33 said a re-ask "in other forms or words, or whose question transcript
/// lands late, is never Aster's echo". That holds only for a re-ask that opens with its own words, or that differs from
/// its question in plain digits. Now also folded (`folded`): ordinals ("the 22nd" / "the twenty second"), a percent
/// sign ("20%" / "twenty percent") and clock suffixes ("6pm" / "six p.m."). And the question of the wearer's turn right
/// before counts for `previousTurnWithin` (a slow lookup's answer starts 15 s or more after it), any other line for
/// `previousWithin`. What is left cannot be told from an echo by words alone: a re-ask whose words are the reply's own
/// opening, with no recent line that holds them in order (reworded: "Next train to York?" after "What time does the
/// York train leave?"; "half six" against "6:30"; a question whose transcript lands only after the repeat's), is judged
/// as Aster's own words heard back. The speech's own start (`audio_start_ms`: an echo cannot begin before the reply is
/// audible) was checked as the other signal and is not used: over the 22-25 Oct logs, the start it gives (the previous
/// speech_stopped's arrival plus the server audio between them) came 1.9 s to 14 min too early in 6 of 113 speech starts
/// with the mic open throughout (the server's input audio ran short of the phone's clock), so it would have called
/// Aster's own words, heard 0.1 s into a reply, speech that began seconds before the reply.
///
/// s1025 r3 fix-up (skeptic, nit): other forms a recogniser writes either way were still dropped as echoes at every
/// timing, their question 0 s old ("£15" / "fifteen pounds", "$20", "18°", "No. 9", "per cent", "Dr" / "Doctor", "St" /
/// "Saint", "6:15" / "quarter past six"). Words can tell these apart, as with "%": they are folded too (`spokenForms`,
/// `folded`), and so is "half six" against "6:30". Left as above: a re-ask reworded into the reply's opening, and a
/// question whose transcript lands only after the repeat's.
enum EchoGuard {
    /// What a turn heard while Aster spoke is.
    enum Verdict: Equatable, Sendable {
        /// The wearer's own words (no echo shape).
        case wearer
        /// Aster's own speech heard back.
        case echo
        /// It has the echo shape, but the wearer's own previous line holds its words at least as closely: the wearer asked
        /// again as the reply (which restates the question) started.
        case askedAgain
    }

    /// What the phone knew when the turn's speech started.
    struct Start: Equatable, Sendable {
        let at: Double
        /// Aster was audible then: the player's playout signal (`RealtimeClient.playoutActive`), which stays on 350 ms
        /// after the last sample (400 ms on the stock device); nothing is added after it.
        let asterAudible: Bool
        /// How long the reply whose words `playing` holds had been audible then: from its first audible edge (nil when
        /// Aster was silent, or that reply's audible start was not seen).
        let audibleFor: Double?
        /// What Aster was saying then (the reply's words so far).
        let playing: String
        /// The response whose words those were (a phone line the echo cut is said again).
        let responseId: String?
        /// Voice barge-in was already off (the server did not cut Aster for this speech).
        let halfDuplex: Bool
    }

    /// An echo starts within this long of the reply becoming audible [M]: 25 Oct's started 0.23 s in; a wearer who barges
    /// in later has heard the words they repeat.
    static let onsetWithin: Double = 1.0
    /// Fewest words a turn needs before it can be called an echo [M]: 25 Oct's was three ("lens is off"); a two-word
    /// repeat over Aster ("Platform three?") is far more likely the wearer's question.
    static let minWords = 3
    /// Share of the turn's words that must follow Aster's opening words in order [M].
    static let share = 0.8
    /// The reply's opening words a turn is compared with: as many as the turn has, plus this many [M].
    static let openingSlack = 2
    /// After an echo, voice barge-in stays off this long [M].
    static let halfDuplexHold: Double = 30
    /// s1025 r2 re-check 2 (should-fix): only a previous wearer line from this long before the turn's transcript can make
    /// it the wearer asking again [M]. A re-ask's question transcript lands seconds before it; the controller's last line
    /// outlives calls until Forget, so an old line could let an echo through.
    static let previousWithin: Double = 15
    /// s1025 r3 (re-check 3, should-fix): the transcript of the wearer's turn right before this one (no other speech
    /// started between them) counts this long [M]: a re-ask as a slow lookup's answer starts comes 15 s or more after its
    /// question, and f7cdc61's 15 s dropped it (58 of 66 timings from 15.1 s). Longer than any quick lookup; a delivered
    /// result's echo let through this way is answered, so its words are not lost (an echo's cut reply comes back only
    /// through `EchoResay`, when its guards hold).
    static let previousTurnWithin: Double = 60

    /// Whether the wearer's previous line, `age` seconds before the turn's transcript, may make the turn the wearer asking
    /// again: within `previousWithin`, or within `previousTurnWithin` when it is the turn right before (`turnBefore`).
    static func previousCounts(age: Double, turnBefore: Bool) -> Bool {
        age <= previousWithin || (turnBefore && age <= previousTurnWithin)
    }

    /// The turn is Aster's own speech heard back (`verdict` is `.echo`).
    static func isEcho(transcript: String, start: Start, previousWearer: String? = nil) -> Bool {
        verdict(transcript: transcript, start: start, previousWearer: previousWearer) == .echo
    }

    /// An echo: the turn started while the reply was audible, within `onsetWithin` of the reply becoming audible, and its
    /// words are the reply's opening words; unless they follow `previousWearer` (the wearer's own previous line) at least
    /// as closely (`askedAgain`). s1025 r2 re-check 2: and it opens where the reply opens (`opensLikeTheReply`).
    static func verdict(transcript: String, start: Start, previousWearer: String?) -> Verdict {
        guard start.asterAudible, let audibleFor = start.audibleFor, audibleFor >= 0, audibleFor <= onsetWithin else {
            return .wearer
        }
        let heard = ScriptedLineGuard.words(transcript, completeOnly: false)
        guard heard.count >= minWords, matchesOpening(heard, start.playing) else { return .wearer }
        if repeatsWearer(transcript: transcript, previous: previousWearer, reference: start.playing) { return .askedAgain }
        return opensLikeTheReply(heard, start.playing) ? .echo : .wearer
    }

    /// Next phone build (w2-cloud-bridge merge): a phone line with fixed words shorter than `minWords` (the machine's
    /// "On it." and "Stopped everything.") heard back whole, starting as an echo starts (while it is audible, within
    /// `onsetWithin` of it becoming audible), is its echo. `verdict`'s opening rule needs `minWords` words and a content
    /// word, so it never caught them and the model answered them as the wearer's. Longer lines keep `verdict` alone.
    static func shortLineHeardBack(transcript: String, line: String, start: Start) -> Bool {
        guard start.asterAudible, let audibleFor = start.audibleFor, audibleFor >= 0, audibleFor <= onsetWithin else {
            return false
        }
        let lineWords = ScriptedLineGuard.words(line, completeOnly: false)
        guard !lineWords.isEmpty, lineWords.count < minWords else { return false }
        return ScriptedLineGuard.words(transcript, completeOnly: false) == lineWords
    }

    /// Next phone build (int-next-3 fix-up, skeptic should-fix): the model's own "On it." (`HandsVoice.ackLine`), its
    /// preamble before do_task and the usual one (design §1.10: the phone says its own only when that reply had no
    /// audio), heard back whole as the reply that opens with it starts, is its echo, as the phone's own line is
    /// (`shortLineHeardBack`). Only that line: other short words over a model reply stay the wearer's, as `verdict` has
    /// them ("Platform three?"). A reply whose words had not come when the speech started is never judged by it.
    static func modelAckHeardBack(transcript: String, start: Start) -> Bool {
        let ack = ScriptedLineGuard.words(HandsVoice.ackLine, completeOnly: false)
        guard ScriptedLineGuard.words(start.playing, completeOnly: false).starts(with: ack) else { return false }
        return shortLineHeardBack(transcript: transcript, line: HandsVoice.ackLine, start: start)
    }

    /// The heard words follow, in order, the wearer's own previous line at least as closely as the opening words of
    /// `reference` (as many as were heard, plus `openingSlack`): the same share of the turn, or more. s1025 r2 re-check 2:
    /// all three folded first (`folded`), so "6:30" and "six thirty", "When is" and "When's" are the same words. s1025 r3:
    /// in their spoken forms (`spokenForms`: also "20%" and "twenty percent").
    static func repeatsWearer(transcript: String, previous: String?, reference: String) -> Bool {
        guard let previous else { return false }
        let said = spokenForms(previous)
        guard !said.isEmpty else { return false }
        let turn = spokenForms(transcript)
        let opening = Array(spokenForms(reference).prefix(turn.count + openingSlack))
        return WordRuns.common(turn, said).count >= WordRuns.common(turn, opening).count
    }

    /// s1025 r3: a line's words as said (`folded`), a percent sign as the word "percent" (the tokenizer drops "%").
    /// s1025 r3 fix-up (skeptic, nit): so are a currency sign before an amount ("£15" -> "15 pounds", "$", "€"), "°" after
    /// a number ("18°C" -> "18 degrees") and "No." before one ("No. 9" -> "number 9").
    static func spokenForms(_ text: String) -> [String] {
        var t = text.replacingOccurrences(of: "%", with: " percent ")
        for (sign, word) in [("£", "pounds"), ("\\$", "dollars"), ("€", "euros")] {
            t = t.replacingOccurrences(of: sign + #"\s?(\d+(?:[.,]\d+)?)"#, with: "$1 " + word, options: .regularExpression)
        }
        t = t.replacingOccurrences(of: #"(\d)\s?°\s?[CcFf]?(?![A-Za-z])"#, with: "$1 degrees ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?<![A-Za-z])[Nn][Oo]\.\s?(\d)"#, with: "number $1", options: .regularExpression)
        return folded(ScriptedLineGuard.words(t, completeOnly: false))
    }

    /// Words that open a turn or a reply and say nothing of it ("Um, …", "Okay, …", "Sure, …"), skipped by
    /// `opensLikeTheReply` on both sides [M].
    static let openingFillers: Set<String> = ["um", "uh", "er", "erm", "ah", "oh", "hmm", "mm", "so", "well", "okay", "ok",
                                              "right", "sure", "yes", "yeah", "alright", "and", "hey", "aster"]

    /// s1025 r2 re-check 2: an echo starts where the reply starts. The turn's first word (fillers skipped) is one of the
    /// reply's first two (fillers skipped; the recogniser may drop the first). A re-ask opens with its own words ("Is the
    /// six thirty …" over "The six thirty …", "When's the next train …" over "The next train …").
    /// s1025 r3 (re-check 3, should-fix): that rule cost echo recall nobody had measured. Lens A's probe (8 replies, 1,344
    /// synthetic echo judgments): 531 caught against 1,191 without it; a misheard first word 0 of 222 (was 174), "I …" in
    /// front 0 of 228 (was 180), "The …" in front 24 of 228 (was 180). The lens line heard as "Lenz is off for now" or
    /// "The lens is off for now" was let through and answered, the 25 Oct failure. So the turn also opens like the reply
    /// when its first word is one edit from the reply's first (both at least `fuzzyLetters` letters: "Lenz" / "Lens"), or
    /// when one of `addedFirstWords` stands just before the reply's first word. Lens A's probe, rebuilt on this tree: the
    /// same re-asks and early barge-ins are dropped with or without these two (11 of 50 re-ask shapes, 5 of 10 barge-ins),
    /// and the three kinds are caught again (126, 180 and 180; 993 of 1,344 in all). Left: an echo heard from the reply's
    /// third word on (24 of 174; was 174) still looks like the wearer's own words.
    /// s1025 r3 fix-up (skeptic, nit): "the same re-asks are dropped" held on lens A's grid only. The two clauses cost
    /// wearer turns off it: a turn that is the reply's opening with "the", "a", "it" or "I" in front, or with a first word
    /// one edit off, and no recent line holding its words, is now judged Aster's echo at every timing within the onset
    /// (the skeptic's fresh set: 6 of 9, all kept at 05e26eb; "The Kirkgate market opens at eight?" over "Kirkgate market
    /// opens at eight tomorrow.", "Train to York every half hour?" over "Trains to York …"). With its question in the
    /// window it is the wearer asking again. Echo recall is the other side of the trade (above). One edit only: two
    /// ("Lass" / "Lens", "Pottery" / "Battery") is the wearer's. Still missed as echoes: a split word ("Kirk gate"), a
    /// first word two edits off, and an echo heard from the reply's third word on.
    static func opensLikeTheReply(_ heard: [String], _ reference: String) -> Bool {
        let turn = heard.filter { !openingFillers.contains($0) }
        guard let first = turn.first else { return false }
        let reply = ScriptedLineGuard.words(reference, completeOnly: false).filter { !openingFillers.contains($0) }
        if reply.prefix(2).contains(first) { return true }
        guard let lead = reply.first else { return false }
        if first.count >= fuzzyLetters, lead.count >= fuzzyLetters, oneEditApart(first, lead) { return true }
        return addedFirstWords.contains(first) && turn.count >= 2 && turn[1] == lead
    }

    /// s1025 r3: the shortest words a misheard first word is matched for, one edit apart [M] ("lens" / "lenz"; never
    /// "is" / "it").
    static let fuzzyLetters = 4
    /// s1025 r3: short words a recogniser puts in front of what it heard [M] ("The lens is off …", "I lens is off …").
    static let addedFirstWords: Set<String> = ["the", "i", "a", "it"]

    /// At most one letter inserted, deleted or changed turns `a` into `b`.
    static func oneEditApart(_ a: String, _ b: String) -> Bool {
        let x = Array(a), y = Array(b)
        guard abs(x.count - y.count) <= 1 else { return false }
        var i = 0, j = 0, edits = 0
        while i < x.count, j < y.count {
            if x[i] == y[j] {
                i += 1
                j += 1
                continue
            }
            edits += 1
            if edits > 1 { return false }
            if x.count > y.count { i += 1 } else if x.count < y.count { j += 1 } else { i += 1; j += 1 }
        }
        return edits + (x.count - i) + (y.count - j) <= 1
    }

    private static let smallNumbers = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
                                       "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
                                       "eighteen", "nineteen"]
    private static let tensNumbers = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]
    private static let smallOrdinals = ["", "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth",
                                        "ninth", "tenth", "eleventh", "twelfth", "thirteenth", "fourteenth", "fifteenth",
                                        "sixteenth", "seventeenth", "eighteenth", "nineteenth"]
    private static let tensOrdinals = ["", "", "twentieth", "thirtieth", "fortieth", "fiftieth", "sixtieth", "seventieth",
                                       "eightieth", "ninetieth"]

    /// s1025 r2 re-check 2: words in the forms a speech recogniser writes either way, for comparing a turn with the
    /// wearer's previous line. A contraction is two words ("when's" -> "when is", "isn't" -> "is not", "can't" -> "can
    /// not", "I'll" -> "I will"); a run of digits is its spoken words ("6" "30" (6:30) -> "six thirty", "05" -> "oh
    /// five", "2026" -> "twenty twenty six"; longer numbers stay digits). s1025 r3 (re-check 3): an ordinal is its spoken
    /// words ("22nd" -> "twenty second", "30th" -> "thirtieth"; 100th and on stay), and a clock suffix is one word however
    /// it was written ("7am" -> "seven am", "a" "m" (a.m.) -> "am", "pm" likewise). s1025 r3 fix-up (skeptic, nit): "per
    /// cent" is "percent"; a short form is one word either way ("Doctor" -> "dr", "Street" and "Saint" -> "st", "Road" ->
    /// "rd"); and a clock time in words is its digits' words ("quarter past six" -> "six fifteen", "half past two" and
    /// "half two" -> "two thirty", "quarter to one" -> "twelve forty five").
    static func folded(_ words: [String]) -> [String] {
        var out: [String] = []
        for word in words {
            if word == "m", let last = out.last, last == "a" || last == "p" {
                out[out.count - 1] = last + "m"
                continue
            }
            if word == "cent", out.last == "per" {
                out[out.count - 1] = "percent"
                continue
            }
            let forms = foldedWord(word)
            if forms.count == 1, let hour = hourWords.firstIndex(of: forms[0]) {
                let tail = Array(out.suffix(2))
                if tail == ["quarter", "past"] || tail == ["half", "past"] {
                    out.removeLast(2)
                    out += [forms[0], tail[0] == "quarter" ? "fifteen" : "thirty"]
                    continue
                }
                if tail == ["quarter", "to"] {
                    out.removeLast(2)
                    out += [hourWords[(hour + 11) % 12], "forty", "five"]
                    continue
                }
                if out.last == "half" {
                    out[out.count - 1] = forms[0]
                    out.append("thirty")
                    continue
                }
            }
            out += forms.map { shortForms[$0] ?? $0 }
        }
        return out
    }

    /// The hours a clock time in words names ("half six").
    private static let hourWords = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven",
                                    "twelve"]
    /// s1025 r3 fix-up: short forms a recogniser writes either way, as one word [M].
    private static let shortForms: [String: String] = ["doctor": "dr", "street": "st", "saint": "st", "road": "rd",
                                                       "avenue": "ave", "mister": "mr", "missus": "mrs", "mount": "mt"]

    private static func foldedWord(_ word: String) -> [String] {
        if word.allSatisfy(\.isNumber) { return spoken(word) }
        let digits = String(word.prefix { $0.isNumber })
        if !digits.isEmpty {
            let suffix = String(word.dropFirst(digits.count))
            if suffix == "am" || suffix == "pm" { return spoken(digits) + [suffix] }
            if ["st", "nd", "rd", "th"].contains(suffix), let words = ordinal(digits) { return words }
        }
        for (suffix, full) in [("n't", "not"), ("'re", "are"), ("'ll", "will"), ("'ve", "have"), ("'m", "am"),
                               ("'d", "would"), ("'s", "is")] where word.hasSuffix(suffix) && word.count > suffix.count {
            let stem = String(word.dropLast(suffix.count))
            switch word {
            case "can't": return ["can", "not"]
            case "won't": return ["will", "not"]
            case "shan't": return ["shall", "not"]
            case "let's": return ["let", "us"]
            default: return [stem, full]
            }
        }
        return [word]
    }

    /// 1-99 as spoken ordinal words ("21" -> "twenty first"); nil otherwise.
    static func ordinal(_ digits: String) -> [String]? {
        guard let n = Int(digits), n >= 1, n < 100 else { return nil }
        if n < 20 { return [smallOrdinals[n]] }
        return n % 10 == 0 ? [tensOrdinals[n / 10]] : [tensNumbers[n / 10], smallOrdinals[n % 10]]
    }

    /// A run of digits as spoken: 0-99 in words, "05" as "oh five", "00" as "o'clock", 100-999 with "hundred", four
    /// digits as two pairs; anything longer stays digits.
    static func spoken(_ digits: String) -> [String] {
        guard let n = Int(digits), n >= 0 else { return [digits] }
        if digits.count == 2, digits.hasPrefix("0") { return n == 0 ? ["o'clock"] : ["oh", smallNumbers[n]] }
        switch n {
        case 0..<20: return [smallNumbers[n]]
        case 20..<100: return n % 10 == 0 ? [tensNumbers[n / 10]] : [tensNumbers[n / 10], smallNumbers[n % 10]]
        case 100..<1000: return [smallNumbers[n / 100], "hundred"] + (n % 100 == 0 ? [] : spoken(String(n % 100)))
        case 1000..<10000:
            let low = n % 100
            return spoken(String(n / 100)) + (low == 0 ? ["hundred"] : low < 10 ? ["oh", smallNumbers[low]] : spoken(String(low)))
        default: return [digits]
        }
    }

    /// At least `share` of the heard words (and at least `minWords`) follow, in order, the opening words of `reference`
    /// (as many as were heard, plus `openingSlack`), one of them a content word (never a run of "I", "the", "now" alone).
    static func matchesOpening(_ heard: [String], _ reference: String) -> Bool {
        let opening = Array(ScriptedLineGuard.words(reference, completeOnly: false).prefix(heard.count + openingSlack))
        guard !opening.isEmpty else { return false }
        let common = WordRuns.common(heard, opening)
        let need = max(minWords, Int((Double(heard.count) * share).rounded(.up)))
        return common.count >= need && !ScriptedLineGuard.contentWords(common).isEmpty
    }
}

/// Word sequences compared in order (a longest common subsequence: words may be skipped on either side).
enum WordRuns {
    /// The longest run of words `a` and `b` share in order.
    static func common(_ a: [String], _ b: [String]) -> [String] {
        guard !a.isEmpty, !b.isEmpty else { return [] }
        var table = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                table[i][j] = a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var out: [String] = []
        var i = 0
        var j = 0
        while i < a.count, j < b.count {
            if a[i] == b[j] {
                out.append(a[i])
                i += 1
                j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return out
    }
}

// MARK: - s1025 r3 (T5): a model reply the server cut at Aster's own echo

/// s1025 r3 (T5): with voice barge-in on, the server cancels the reply that is playing when Aster's own echo starts (its
/// `response.done` cancelled with `turn_detected`; on 25 Oct a second response.done for a line already generated, 1 ms
/// after the echo's speech_started and 2.9 s before its transcript), and the echo is ignored. A phone line cut that way is
/// said again (`ToolRouter.respeakAfterEcho`); a model reply was lost: the wearer heard about a second of it, then silence
/// with "Pinch to stop" for the hold. Now such a reply is owed once more as a phone line with exact words (`reason`:
/// answer class, at most `maxAge` old, the no-context shape and the guard, as any line), when every guard of `decide`
/// holds: the whole sentences it had generated before the cut (`wholeSentences`), at most `maxWords`. Never after a
/// `.wearer` or `.askedAgain` verdict, never for a phone line (its own respeak), never twice (per response and per
/// wording, in a conversation: `ToolRouter.resayAfterEcho`). The hold is already on, so the server cannot cut it again,
/// and its own echo is judged as a phone line's (f7cdc61).
///
/// Risks (a design, not an observed case: the only 25 Oct echo cut the lens line): a turn wrongly ruled an echo makes
/// Aster repeat itself instead of answering (bounded by `EchoGuard`'s opening-words rule and the asked-again exemption,
/// both unchanged); a reply cut while it was still being generated is said again shorter (whole sentences only); a late
/// resay after the wearer moved on (bounded by the answer-class drop on a newer reply and the 8 s caps); the echo item
/// stays in the server's conversation, as before. Every value here is a design value [M]. Nothing here is
/// hardware-verified.
enum EchoResay {
    /// The phone line's scripted reason (`ScriptedLinePolicy.answerPrefixes`, `ScriptedResponse.fixedPrefixes`).
    static let reason = "echo_resay"
    /// The cut is at most this old when the echo's words land [M].
    static let cutWithin: Double = 8
    /// The owed line's maximum age [M] (an answer line: also dropped once a newer wearer turn got its own reply).
    static let maxAge: Double = 8
    /// The most words said again [M]: whole sentences only.
    static let maxWords = 60

    /// What the phone keeps of a recent reply until an echo's words land; each of its `response.done` adds to it
    /// (ConversationController+SelfSpeech `noteEchoReplyDone`).
    struct Reply: Equatable, Sendable {
        let responseId: String
        /// Its words at its latest `response.done` (the most it had generated; a later, shorter one never replaces them).
        var transcript = ""
        /// A `response.done` of it said `completed`: it had been generated to its end.
        var completed = false
        /// It carried a delivered result (`DeliveryBook`, read before the record goes at the reply's first done).
        var delivered = false
        /// A `response.done` of it listed a function call.
        var hadCall = false
        /// When a `response.done` of it said `cancelled` with `turn_detected` (the server's VAD cut it); nil = never.
        var cutAt: Double?
        /// Quality 25 Oct r3 landing fix-up (the turn-taking check's nit 1): a `response.done` of it had audio or text, or
        /// a call other than wait_for_user. One without (the echo's own reply declined as side talk) was heard by no one
        /// and is never a newer response (ConversationController+SelfSpeech `resayCutReply`).
        var madeOutput = false

        init(responseId: String) { self.responseId = responseId }
    }

    /// Why a cut reply is not said again (`echo_resay {phase: skipped, why}`, checked in this order).
    enum Why: String, Sendable, CaseIterable {
        /// A phone line: it has its own respeak (`ToolRouter.respeakAfterEcho`).
        case phoneLine = "phone_line"
        /// Voice barge-in was already off when the echo started: the server did not cut it.
        case halfDuplex = "half_duplex"
        /// Neither the wearer's reply nor a delivered result's.
        case origin
        /// No `turn_detected` cancel of it at or after the echo's start.
        case notCut = "not_cut"
        /// Quality 25 Oct r3 landing (seam 4's rule): the wearer's Stop (a pinch or a spoken "stop") came since it became
        /// audible.
        case stopped
        case functionCall = "function_call"
        /// A wearer turn started after the echo's.
        case newerTurn = "newer_turn"
        /// A response was created after it (the echo's own reply, cancelled now, aside), or one ended after its cut;
        /// Quality 25 Oct r3 landing fix-up: never one done with no audio, text or call of its own (`Reply.madeOutput`).
        case newerResponse = "newer_response"
        /// The cut was more than `cutWithin` before the echo's words landed.
        case tooOld = "too_old"
        /// It had generated no whole sentence within `maxWords`.
        case noSentence = "no_sentence"
        /// That response or that wording was said again before in this conversation (`ToolRouter.resayAfterEcho`).
        case resaid
    }

    enum Decision: Equatable, Sendable {
        /// Say `text` (its whole sentences) once more.
        case owe(text: String, words: Int, sentences: Int)
        case skip(Why)
    }

    /// Whether the reply that was playing at the echo's start (`start.responseId`) is said once more, with its words. It
    /// is not a phone line (`phoneLine`), voice barge-in was on (`start.halfDuplex` false), it is the wearer's reply or a
    /// delivered result's (`origin`, `reply.delivered`), the server cancelled it with turn_detected at or after the echo's
    /// start, it had no function call, no newer wearer turn started and no newer response was created (`newerTurn`,
    /// `newerResponse`), and the cut is at most `cutWithin` before `t` (when the echo's words landed). The words: the
    /// longer of its words at the cut and the words playing at the echo's start (a reply in two audio items has only the
    /// second's transcript at the cut, as each item's transcript replaces the words so far, while the words playing at the
    /// echo's start hold both), whole sentences only (the reply's own end counts only for its words at a completed done);
    /// none is `noSentence`. Quality 25 Oct r3 landing: never once the wearer stopped Aster (`stoppedAt`, the last Stop)
    /// since the reply became audible (`start.audibleFor` before the echo's start), as a phone line the wearer stopped is
    /// never said again after an echo (seam 4).
    static func decide(start: EchoGuard.Start, phoneLine: Bool, origin: ResponseOrigin?, reply: Reply?, newerTurn: Bool,
                       newerResponse: Bool, stoppedAt: Double? = nil, at t: Double) -> Decision {
        if phoneLine { return .skip(.phoneLine) }
        if start.halfDuplex { return .skip(.halfDuplex) }
        switch origin {
        case .wearerVoice?, .wearerText?: break
        case .phone?: if reply?.delivered != true { return .skip(.origin) }
        case nil: return .skip(.origin)
        }
        guard let reply, reply.responseId == start.responseId, let cutAt = reply.cutAt, cutAt >= start.at else {
            return .skip(.notCut)
        }
        if let stoppedAt, stoppedAt >= start.at - max(0, start.audibleFor ?? 0) { return .skip(.stopped) }
        if reply.hadCall { return .skip(.functionCall) }
        if newerTurn { return .skip(.newerTurn) }
        if newerResponse { return .skip(.newerResponse) }
        if t - cutAt > cutWithin { return .skip(.tooOld) }
        let atCut = wordCount(reply.transcript) >= wordCount(start.playing)
        let text = atCut ? reply.transcript : start.playing
        guard let whole = wholeSentences(text, complete: atCut && reply.completed) else { return .skip(.noSentence) }
        return .owe(text: whole.text, words: whole.words, sentences: whole.sentences)
    }

    /// Words as spoken: runs between spaces.
    static func wordCount(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }

    /// Marks that end a sentence, and the quotes or brackets that may close it after the mark.
    private static let enders: Set<Character> = [".", "!", "?"]
    private static let closers: Set<Character> = ["\"", "'", "\u{201D}", "\u{2019}", ")", "]"]
    /// Words whose point never ends a sentence [M]: titles and short forms ("Dr. Okafor", "e.g. the Quay Street cafe").
    /// "No." only before a number ("No. 9"; "The answer is no." ends one). Quality 25 Oct r3 landing fix-up (the
    /// turn-taking check's nit 3): a time's "a.m." or "p.m." is a letter-dot-letter run (`pointOfAWord`), no longer
    /// one of these, so "Doors open at 7 p.m. The show …" has a whole first sentence again.
    static let pointWords: Set<String> = ["mr", "mrs", "ms", "dr", "prof", "st", "mt", "vs", "e.g", "i.e", "approx"]

    /// The whole sentences `text` opens with, at most `maxWords` words in all (a sentence that would pass the cap, and
    /// every one after it, are left out). A sentence ends at ".", "!" or "?" (a closing quote or bracket may follow) with
    /// a space after it; the text's own end ends one only when `complete` (the reply had been generated to its end: a
    /// point at the end of a reply cut while being generated may be "£4." of "£4.50"). A number's point ("18.05") is
    /// followed by no space; a title's ("Dr."), "No." before a number and an ellipsis ("...", "…") end none. nil when
    /// there is no whole sentence.
    static func wholeSentences(_ text: String, complete: Bool, maxWords: Int = maxWords)
        -> (text: String, words: Int, sentences: Int)? {
        let chars = Array(text)
        var ends: [Int] = []   // the index just past each sentence
        var i = 0
        while i < chars.count {
            guard enders.contains(chars[i]) else {
                i += 1
                continue
            }
            var j = i + 1
            while j < chars.count, enders.contains(chars[j]) { j += 1 }
            let marks = chars[i..<j]
            while j < chars.count, closers.contains(chars[j]) { j += 1 }
            let atEnd = chars[j...].allSatisfy(\.isWhitespace)
            let spaced = atEnd ? complete : chars[j].isWhitespace
            let ellipsis = marks.count > 1 && marks.allSatisfy { $0 == "." }
            if spaced, !ellipsis, !pointOfAWord(chars, mark: i, next: j) { ends.append(j) }
            i = j
        }
        if complete, ends.last.map({ !chars[$0...].allSatisfy(\.isWhitespace) }) ?? true { ends.append(chars.count) }
        var kept: (end: Int, words: Int, sentences: Int)?
        var from = 0
        var words = 0
        var sentences = 0
        for end in ends {
            let sentence = String(chars[from..<end])
            from = end
            guard sentence.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            let n = wordCount(sentence)
            guard words + n <= maxWords else { break }
            words += n
            sentences += 1
            kept = (end, words, sentences)
        }
        guard let kept else { return nil }
        return (String(chars[..<kept.end]).trimmingCharacters(in: .whitespacesAndNewlines), kept.words, kept.sentences)
    }

    /// The point at `mark` belongs to the word before it (`pointWords`, or "No." before a number), so it ends no sentence.
    /// Quality 25 Oct r3 landing fix-up (the turn-taking check's nit 3): the last point of a letter-dot-letter run ("a.m",
    /// "p.m", "U.K") belongs to it only before a lower-case word ("9 a.m. on Saturdays", "the U.K. are"); before a
    /// capital it ends the sentence too ("7 p.m. The show").
    private static func pointOfAWord(_ chars: [Character], mark: Int, next: Int) -> Bool {
        guard chars[mark] == "." else { return false }
        var k = mark
        while k > 0, chars[k - 1].isLetter || chars[k - 1] == "." { k -= 1 }
        let word = String(chars[k..<mark]).lowercased()
        if pointWords.contains(word) { return true }
        let following = chars[next...].first { !$0.isWhitespace }
        if word.contains("."), word.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty }) {
            return following?.isUppercase != true
        }
        return word == "no" && following?.isNumber == true
    }
}
