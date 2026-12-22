// r2 (s1023, docs/s1023/r2-design.md §2 and its Critique): who Aster answers, and how quietly.
// Owner: r2.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). ConversationController applies these.
//
// - The model decides side talk: it calls wait_for_user and says nothing. In real sessions it never did
//   (0 of about 300 wearer-voice replies), and every line was answered, side talk included.
//   The phone now owns the addressing rules in the live session (Critique MUST-6): `sessionInstructions` cuts the
//   server's trailing "# Addressing" section (00017 still asks for a timing rule the model cannot apply) and appends
//   the phone's block: a silent check before every reply (is this a question or request to Aster?), the signs that it
//   is not (someone else, text for the computer, narration, thinking aloud, fillers; no decoys, MUST-5) and the signs
//   that it is. lane-addr replaced r2's tie-breaker (any question or request that may be for Aster is, Critique
//   point 5) on purpose: an unsure turn is silent unless it is a question about something Aster can do (convbench,
//   text: side talk silent on 62% of turns against r2's 12%, every real request still answered). It works with the
//   live backend as it is; the server text is only a later convenience.
// - Nothing deterministic would protect a real request the model declines, so a declined turn that addressed Aster by
//   name, came right after a deliberate Talk, or followed a bare "Aster" is answered after all (`declineOverride`,
//   MUST-7): only when it has request words, and in strict mode only when named (r2 review). Only the name used as an
//   address counts, never a mention ("Sam, Aster's the assistant…"), and a request for quiet in any words ("Aster,
//   that's enough", "not now", "please stop", "hold on a moment") is never answered after all (r2 fix, review #8, #17).
// - A bare "Aster" gets the ack earcon (or the lens's Listening), never a sentence: the model's reply to that very
//   turn is cancelled only when it is safe to (`cancelsBareNameReply`, MUST-8); otherwise its "Yes?" stands. After a
//   request that got no answer, the name gets that request answered instead (r2 fix, review #2): by the model's own
//   reply when it stands, by a note when the phone cut that reply and nothing follows the name (`bareNameRescueWait`);
//   either way only if those words asked Aster something, and never in strict mode (the name only; its block keeps
//   "Yes?").
// Measured in text (convbench) and audio (voicebench) for the default wording; a scored glasses session must
// still confirm it before anything is claimed.

import Foundation

enum AddressingRules {
    // MARK: Instructions (Critique MUST-5, MUST-6, point 19)

    /// The context block's "Mode:" line (inside its 150-token budget).
    static func modeLine(strict: Bool) -> String {
        strict ? "strict: answer only when named Aster" : "a question or request to you? If not, wait_for_user"
    }

    static let heading = "# Addressing"
    /// The server prompt's addressing section starts here (backend `VOICE_ADDRESSING`, its last section today).
    static let serverMarker = "\n\n# Addressing\n"
    /// Opens the phone's block when the server's own could not be found and cut.
    static let precedenceLine = "These rules replace any Addressing rules above."

    /// lane-addr (cand-2, after r2 fix review #3): a short decision procedure before every reply. With r2's text the
    /// model stayed silent on 12% of convbench side-talk turns: its tie-breaker ("If you are not sure whether a question
    /// or request is for you, it is for you", Critique point 5) sent every turn that sounded like a question or request
    /// to Aster. Now the check comes first, even before saying what Aster can't do; talk with people nearby, text for
    /// the computer, narration and thinking aloud are side talk even right after an answer; a remark about the user is
    /// for Aster when said in reply to Aster. The tie-break is replaced on purpose: an unsure turn is silent unless it is
    /// a question about something Aster can do (real requests stayed answered in convbench, unnamed indirect ones and
    /// ones Aster can't do included). "phone" stays out: Aster itself runs on the phone (Critique MUST-5).
    static let defaultRules = "Before every reply, check silently: is this a question or request to you? This check "
        + "comes before every other rule, including saying what you can't do. The user also talks to people nearby, "
        + "to their computer and to themselves, and your last answer does not make the next words yours.\n"
        + "Signs it is not, even when it says \"you\" or sounds like a question or request: it calls someone else by "
        + "name or pet name (\"Sam, …\") or wakes another assistant (\"Hey Siri\", \"Alexa\", \"Hey Meta\"); it is "
        + "for a person there: passing, handing or fetching something, or ordering food or drink from staff (you "
        + "never do these, so never answer them); it is text for their computer: dictation with spoken punctuation or "
        + "layout words, or words to put or type into a message, document or code (never repeat or rewrite them); it "
        + "is text read aloud; it narrates what the user is doing or about to do (\"now I'll…\", \"let me just…\"), "
        + "or thinks aloud; it answers, corrects or chooses something you never mentioned (\"no, not that one\"); a "
        + "lone filler (\"hmm\", \"um\"), silence, other voices, TV, music or noise.\n"
        + "Signs it is: your name (\"Aster, …\", \"…, Aster?\"); it asks for information, or asks you to find, check, "
        + "work out, translate, show, recall or remember something; it follows up on your last answer; it replies to "
        + "what you just said (thanks, or an answer to your question); it tells you about the user, their plans, "
        + "people or work in reply to you.\n"
        + "If unsure and it is not a question about something you can do, it is not for you.\n"
        + "Reply only to a question or request to you. For everything else, call wait_for_user with no text at all: "
        + "no \"Got it\", no \"I can't…\", no repeating or rewriting their words, never \"I'm here\" or \"I didn't "
        + "catch that\"."
    /// The server's strict rule, unchanged.
    static let strictRules = "Respond only when the user's turn starts with or contains \"Aster\". For everything "
        + "else, including follow-ups without the name, call wait_for_user and say nothing."
    /// r2 fix (review #2): the bare name after a request that got no answer asks for that answer, not "Yes?" (when the
    /// phone cut the reply to the name, the phone answers it: `bareNameRescueNote`).
    static let bareNameRule = "If the user says only your name: if their last request is still unanswered, answer it "
        + "now; otherwise say \"Yes?\" and nothing else."
    /// r2 follow-up (bare-name skeptic, review #2): strict mode keeps r2's own rule, so the prompt and the phone
    /// agree. The phone never answers the words before a bare name there (`planAnswerBeforeBareName`: the name only),
    /// and those words are an unnamed turn the strict rule tells the model to leave alone; told to answer a request
    /// still unanswered, it answered talk with a cashier or a friend whenever the phone could not cut its reply to the
    /// name in time.
    static let strictBareNameRule = "If the user says only your name, say \"Yes?\" and nothing else."
    /// r2 fix (review #8): a request for quiet or to wait is honoured with silence, not "Okay" (both modes). The phone
    /// also stops Aster for the named ones (`VoiceCommandParser.namedStop`) and never answers the decline of any
    /// of them after all (`asksForQuiet`).
    static let quietRule = "If the user only asks you to stop, wait or be quiet (\"that's enough\", \"shh\", \"not now\", "
        + "\"hold on\"), call wait_for_user and say nothing."

    /// S1034 (finding #7 of the 27 Oct review): how long Aster talks. On 27 Oct 12 of 46 replies ran 150 characters or
    /// more (up to 292 for a 15-character question; an unsure comparison answer ran 242) and the wearer talked over Aster
    /// 13 times in 11 minutes. Spoken length was capped only on result lines (QuickSearchPolicy); everything else was left
    /// to the server prompt. Phone text, so it ships with the app (no deploy), in both modes, after the bare-name rule and
    /// before the quiet rule (the addressing rules still end with the quiet rule, then the lookup rules). Pinned, not
    /// benched; reply lengths are to be measured on the glasses.
    /// S1034 fix-up (skeptic): the unsure sentence covers only what is still unsure after a lookup, or cannot be looked
    /// up, so a fact Aster can find is searched (the lookup rules), not answered "I'm not sure".
    /// Results the phone asks to be given each (the combined-results note) and options the wearer asked to compare are
    /// not a list, so they are never cut to two and "Want more?".
    static let spokenLengthRule = "Keep spoken answers short: about two sentences, unless the user asks for more detail. "
        + "Never read out a list: give the one or two that matter most and ask \"Want more?\" (results you are told to "
        + "give each of, and options the user asked to compare, are not a list). If you are still unsure after looking "
        + "it up, or it cannot be looked up, say so in one sentence."

    /// s1025 quality (L1, L2; 25 Oct glasses test): lookups. Asked to find two venues and compare their prices, the
    /// model asked the wearer for the venue names four times and never searched; once the act was named it looked up
    /// only the step it had promised (the venues) and stopped. Neither the server prompt nor the phone's block said
    /// that findable facts are searched, not asked for, nor that the whole request is finished. Phone text, so it ships
    /// with the app (no deploy); it follows the addressing check, so it never makes side talk Aster's. Measured in
    /// text (convbench `lookup_followthrough`); a glasses session must still confirm it. L3: the act's name, misheard
    /// mid-sentence, was searched as "concert": a general word never stands in for a name not caught.
    /// s1025 r2 (review: round 1 held only for wording close to the founder's): iterated in text against paraphrases
    /// ("two different places", "which is cheaper", no place word, the act known or not; convbench lookup_followthrough).
    /// The model asked "Which two venues?" whenever "places" was said until the rules said the user never names them,
    /// showed how to search with the act alone (placeholders, never a real name) and gave a wrong/right example. One
    /// ask, after RECENT CONVERSATION and recall; a repeat gets one sentence, never the same question (server rule). An
    /// unusual name is searched as heard, not confirmed.
    /// Responsive round (bg-search, 27 Oct: comparisons were too slow): on S1031 a comparison's
    /// searches ran one after another in separate responses (t=111.5 then 125.3; 436.9, 450.4, 472.6) and only once in
    /// one response, although "one quick_search per option in the same response" was already here; a comparison now has
    /// its own rule: every option at once, never one, its answer, then the next. The router runs the searches of one
    /// response together (QuickSearchBackgroundHostTests pins it). Not measured in convbench (no paid benches this round).
    /// S1034 (finding #8 of the 27 Oct review): on all 11 lookups the search started 0.9-2.0 s after the wearer stopped
    /// talking. The model called quick_search after its spoken preamble (up to 87 characters), and the router starts a
    /// search when its response is done (`handleCompleted`). The rules now open with the search before any words, then one
    /// short line at most; a response with no words owes no create (ResponseOrdering: the searching banner is the cue;
    /// QuickSearchBackgroundHostTests pins it). Pinned, not benched; the time from the wearer's last word to the search
    /// starting is to be measured on the glasses.
    /// S1034 fix-up (skeptic): the line applies when Aster searches; recall first, asking for a missing name and saying
    /// the part a result already covers keep their own rules below it (s1025 L1-L3), so it never sends a search
    /// without a name or ahead of recall.
    static let lookupRules = "# Lookups\n"
        + "- When you search, call quick_search (or research) before any spoken words, then say at most one short "
        + "line (\"Checking.\"). Recall first, asking for a missing name, and saying the part a result already "
        + "covers still follow the rules below.\n"
        + "- You find venues, places, dates, times, prices, line-ups and listings yourself; the user never has "
        + "to name them. \"Both places\", \"the two venues\", \"their other show\" and \"which is cheaper\" ask you to "
        + "find them. Never ask which venues or places, or for their names.\n"
        + "- For example, asked to price up a band's two nights: wrong: \"Which two venues?\"; right, if you "
        + "know the band: search both now; right, if you don't: call recall, and only if it has nothing, "
        + "\"Which artist?\".\n"
        + "- To find them you need only who or what it is about (the artist, team, event or product), with the "
        + "city and month if you know them. Search now: one quick_search per option in the same response "
        + "(\"<artist> <city> <month> tickets\"), or research with that name in the question. If you already "
        + "asked which place or date, don't wait: search.\n"
        + "- To compare (prices, venues, times or any options), call quick_search for every option at once, in the "
        + "same response; never search one option, give its answer, and then search the next.\n"
        + "- If you don't know who or what it is about: look in RECENT CONVERSATION, then call recall with "
        + "what they asked about (\"<month> gig <city>\"); if it names it, search with that name. Only if "
        + "neither has it, ask for the name, once, in three words (\"Which artist?\"). If they ask again without "
        + "it, don't ask for the places: say in one short sentence that you need the name to find them. Never "
        + "search without it.\n"
        + "- Search for exactly what they named, as you heard it, every name included, even an unusual one. "
        + "Never put a general word (\"concert\", \"gig\", \"show\") where a name was.\n"
        + "- When the user answers your question, carry out their whole earlier request now (for example the "
        + "prices at both venues), not only the part you asked about.\n"
        + "- When a result covers only part of the request (it names the places or dates but they asked for "
        + "prices or a comparison), say that part in a few words and search for the rest in the same response.\n"
        + "- A date without a year is the next one."

    /// The phone's addressing block. `precedence`: the server's block was not found, so this one says it wins.
    /// s1025 quality: the lookup rules close it, in both modes.
    /// S1034 (finding #7): the spoken-length rule follows the bare-name rule, in both modes.
    static func block(strict: Bool, precedence: Bool) -> String {
        var lines = [heading]
        if precedence { lines.append(precedenceLine) }
        lines.append(strict ? strictRules : defaultRules)
        lines.append(strict ? strictBareNameRule : bareNameRule)
        lines.append(spokenLengthRule)
        lines.append(quietRule)
        lines.append(lookupRules)
        return lines.joined(separator: "\n")
    }

    /// The server prompt without its "# Addressing" section (up to the next top-level heading, or the end); nil when
    /// the prompt has none.
    static func baseWithoutAddressing(_ base: String) -> String? {
        guard let start = base.range(of: serverMarker, options: .backwards) else { return nil }
        let rest = base[start.upperBound...]
        if let next = rest.range(of: "\n# ") {
            return String(base[..<start.lowerBound]) + "\n" + String(rest[next.lowerBound...])
        }
        return String(base[..<start.lowerBound])
    }

    /// What `sendContextNow` sends as the session instructions: the server prompt (its own addressing section cut),
    /// the context block, then the phone's addressing block, last.
    /// Responsive round (fast-reply, 27 Oct): the block stays last on purpose, although the context before it changes
    /// with every send and a reply after a send reads the block again uncached (about 1,000 tokens): the addressing check
    /// is read last, as on the server, and the default rules were measured that way (convbench, voicebench). The context
    /// block's own changing lines come last within it (ConversationContext.render).
    static func sessionInstructions(base: String, context: String, strict: Bool) -> String {
        let cut = baseWithoutAddressing(base)
        return (cut ?? base) + "\n\n" + context + "\n\n" + block(strict: strict, precedence: cut == nil)
    }

    // MARK: A bare "Aster" (Critique MUST-8, points 15, 16)

    /// The phone's lines (notices, status, the phone's own answers) wait this long after a bare-name cancel, or until the
    /// wearer's next turn ends [M].
    static let bareNameHold: Double = 4
    /// r2 fix (review #7): any other create (a result, a tool's answer: an answer already on its way) waits only this
    /// long of that hold. The request that follows a name usually starts within it (as `bareNameRescueWait`); when none
    /// did, "Aster?" was about the request before it, and its answer is what the wearer is waiting for [M].
    static let bareNameAnswerHold: Double = 1.5

    /// Cancels the model's reply to a bare "Aster" only when it is the wearer's own reply to that very item, carries
    /// no phone tag, has made no sound yet, and the wearer will notice the ack or see Listening. Otherwise the model's
    /// "Yes?" stands (never silence, never a cut word, never someone else's answer).
    static func cancelsBareNameReply(responseIsForTheItem: Bool, wearerVoice: Bool, tagged: Bool, outputStarted: Bool,
                                     ackWillPlay: Bool, lensShowsListening: Bool) -> Bool {
        responseIsForTheItem && wearerVoice && !tagged && !outputStarted && (ackWillPlay || lensShowsListening)
    }

    /// The ack is heard: the Sounds setting allows it and no barge-in suppresses it (AudioCuePlayer's rules).
    static func ackWillPlay(soundsAllowAck: Bool, bargeInInForce: Bool) -> Bool { soundsAllowAck && !bargeInInForce }

    // MARK: Declined turns (Critique MUST-7, points 14, 17, 18)

    /// Why a turn the model declined is answered after all.
    enum OverrideWhy: String, Sendable {
        /// It addressed Aster by name (`addressesByName`, never a mention) and is not a phone command.
        case named
        /// It started inside a deliberate Talk window.
        case talkWindow = "talk_window"
        /// It started within `bareNameFollowUp` of a bare "Aster".
        case afterBareName = "after_bare_name"
        /// r2 fix (review #2): it got no answer, then a bare "Aster" followed it and nothing followed the name.
        case followedByBareName = "followed_by_bare_name"
    }

    /// The request that follows a bare "Aster" starts within this long of it (5 of the 10 logged bare names were
    /// followed by the request within 1.6 s) [M].
    static let bareNameFollowUp: Double = 5
    /// A declined turn whose transcript is late is decided after this long without it [M].
    static let declineTranscriptWait: Double = 2
    /// r2 fix (review #6, #16): words that land after that wait still decide the turn once more, but only while it is this
    /// fresh (seconds since its end of speech): a stale question is never answered out of the blue [M].
    static let lateOverrideCap: Double = 8

    /// nil = the decline stands. A phone command is never overridden (the phone runs what it may).
    /// r2 review: never without request words (no transcript, an empty one, or only hesitations is noise or thinking
    /// aloud, and the decline was right: the override would put speech into it). Strict mode answers the name only,
    /// as the phone's own strict rule does (a Talk or a bare name never runs an unnamed command there).
    /// r2 fix (review #8, #17): `.named` needs the name used as an address. A mention to someone else ("Sam, Aster's the
    /// assistant in my glasses", "I'll ask Aster later") is the block's "speech to a named person": answering its decline
    /// 1.5-3 s later put Aster into the conversation, kept the line for History and let LookGuard take a look from it.
    /// A request for quiet or to wait is never answered after all, whatever came before it: silence is what it asks for.
    static func declineOverride(transcript: String?, isPhoneCommand: Bool, inTalkWindow: Bool,
                                afterBareName: Bool, strict: Bool) -> OverrideWhy? {
        guard !isPhoneCommand, let transcript, hasRequestWords(transcript), !asksForQuiet(transcript) else { return nil }
        if addressesByName(transcript) { return .named }
        guard !strict else { return nil }
        if inTalkWindow { return .talkWindow }
        if afterBareName { return .afterBareName }
        return nil
    }

    /// The block's "lone filler": hesitation sounds that are never a request on their own (r2 review). Replies such as
    /// "yes", "no" or "please" are words, not hesitations.
    static let hesitations: Set<String> = ["hmm", "hmmm", "hm", "mm", "mmm", "mhm", "um", "umm", "uh", "uhh", "huh",
                                           "er", "erm", "ah", "eh", "oh"]

    /// Some word besides the name and hesitations (r2 review).
    static func hasRequestWords(_ transcript: String) -> Bool {
        VoiceCommandParser.normalise(transcript).split(separator: " ")
            .contains { $0 != "aster" && !hesitations.contains(String($0)) }
    }

    /// Point 14: what a declined turn may still do on the phone (it only makes Aster quieter).
    static let quietingCommands: Set<VoiceCommand> = [.stop, .pause, .goQuiet, .stopRecording]

    /// The override's create reason: the wearer's own turn being answered (ToolRouter labels it `.wearerText`).
    static let overrideReason = "declined_override"
    /// Injected before the override's plain create (the session instructions and context stay).
    static let overrideNote = "[Note from the Aster phone app: the wearer's last words were meant for you after all. "
        + "Answer them now, briefly.]"
    /// Point 18: side talk that talked over an answer and was declined; the answer is not lost.
    static let cutReplyNote = "[Note from the Aster phone app: your last answer was cut off by other speech before it "
        + "finished. If the wearer says \"go on\", continue it briefly.]"

    // MARK: A request that ends with the name (S1034, 27 Oct finding 6)

    /// A name whose speech started at most this long after the request's speech_stopped, with no reply audio between
    /// (a VAD split, `VADSplitDetector`), ends that request: it is answered as that request (27 Oct 13:19:26: 0.42 s;
    /// VAD splits inside one utterance run up to about 0.8 s) [M].
    static let nameEndsRequestGap: Double = 0.8

    /// The split gap a turn's start reported (nil: no split) is short enough for the name to end the request before it.
    static func nameEndsRequest(splitGap: Double?) -> Bool {
        guard let splitGap else { return false }
        return splitGap >= 0 && splitGap <= nameEndsRequestGap
    }

    // MARK: "Aster?" after a request that got no answer (r2 fix, review #2)

    /// The request a bare "Aster" points back to started at most this long before the name (start to start) [M].
    static let missedRequestWindow: Double = 10
    /// The request that follows a bare name usually starts within 1.6 s of it: this long after the name's ack without
    /// the wearer's next turn, the name was about the request before it [M].
    static let bareNameRescueWait: Double = 1.5
    /// Injected before the plain create for the words before a bare name (the session instructions and context stay).
    /// The phone cannot tell a request the model wrongly declined from narration or talk with someone nearby followed by
    /// "Aster?" and a pause, so the model answers them only if they asked it something, and stays silent otherwise, as
    /// r2's renewal does for words its rules cannot place (`RenewalHandover.resumeIfMeantInstructions`).
    static let bareNameRescueNote = "[Note from the Aster phone app: the wearer said only your name right after their "
        + "previous words, which got no answer. If those words asked you something or asked you to do something, answer "
        + "them now, briefly; if they were not for you (talk with someone nearby, narration, thinking aloud), call "
        + "wait_for_user and say nothing.]"

    /// What a bare "Aster" may point back to: request words that are not a phone command or memory act, nor a request
    /// for quiet, nor a mention of Aster to someone else (when the name is there, it is used as an address).
    static func mayAnswerBeforeBareName(_ transcript: String) -> Bool {
        guard hasRequestWords(transcript), VoiceCommandParser.parse(transcript) == nil, !asksForQuiet(transcript),
              !isMemoryAct(transcript) else { return false }
        return !AddressingPolicy.containsName(transcript) || addressesByName(transcript)
    }

    /// "Off the record" and "forget everything" (`MemoryVoiceAct`): the phone's own acts, like its voice commands
    /// (point 14), never a request for the model.
    static func isMemoryAct(_ transcript: String) -> Bool {
        MemoryVoiceAct.isOffRecord(transcript) || MemoryVoiceAct.isForgetEverything(transcript)
    }

    /// r2 fix (review #18, #19): the words a memory act runs for, said to Aster: they name Aster or Aster answered them,
    /// or (not strict, as for the decline override) the turn started in the follow-up or a Talk window or right after a
    /// bare "Aster". Decided from the turn's own facts as its words land: the reply that marks a turn addressed usually
    /// starts after them ("Aster, off the record." outside the follow-up window never ran), and the model's decline is no
    /// evidence either way ("Aster, off the record." it declined still counts; a colleague's "This is off the record." it
    /// declined never does).
    static func memoryActAddressed(transcript: String, answered: Bool, inFollowUp: Bool, inTalkWindow: Bool,
                                   afterBareName: Bool, strict: Bool) -> Bool {
        if AddressingPolicy.containsName(transcript) || answered { return true }
        return !strict && (inFollowUp || inTalkWindow || afterBareName)
    }

    /// Words in a transcript (point 17 logs counts only).
    static func wordCount(_ text: String?) -> Int? {
        text.map { VoiceCommandParser.normalise($0).split(separator: " ").count }
    }

    // MARK: The name as an address, and requests for quiet (r2 fix, review #8, #17)

    /// Words that may come before the name when it opens a turn ("Hey Aster", "Um, okay, Aster", "No, Aster, …").
    static let openers: Set<String> = ["hey", "hi", "hello", "ok", "okay", "oh", "so", "right", "alright", "well", "yo",
                                       "and", "but", "sorry", "actually", "now", "listen", "yes", "yeah", "no", "wait"]
    /// After an opening "Aster" with no pause mark, an auxiliary starts a question to Aster only with one of
    /// `questionSubjects` next ("Aster can you…", "Aster is it…", "Aster should I…"); otherwise it talks about Aster
    /// ("Aster can show my calendar", "Aster is the assistant in my glasses").
    static let auxiliaries: Set<String> = ["is", "was", "isn't", "wasn't", "has", "hasn't", "had", "hadn't", "does",
                                           "doesn't", "did", "didn't", "can", "can't", "cannot", "could", "couldn't",
                                           "will", "won't", "would", "wouldn't", "should", "shouldn't", "might", "may",
                                           "must"]
    static let questionSubjects: Set<String> = ["you", "u", "ya", "i", "we", "it", "there", "this", "that"]
    /// After an opening "Aster" with no pause mark, these start a statement about Aster, not a request to it
    /// ("Aster told me…", "Aster and I…", "Aster app keeps…").
    static let aboutAster: Set<String> = ["says", "said", "told", "tells", "keeps", "kept", "knows", "knew", "thinks",
                                          "thought", "seems", "seemed", "gets", "got", "gave", "gives", "makes", "made",
                                          "shows", "showed", "works", "worked", "needs", "wants", "likes", "sounds",
                                          "looks", "and", "or", "app", "glasses", "lens", "worker", "build", "itself"]
    /// r2 fix-up (review #17): after an opening "Aster" these leave it to the next word: "Aster just said…" and "Aster
    /// never answers" are about Aster, "Aster just tell me the time" and "Aster still there?" are said to it.
    static let adverbs: Set<String> = ["just", "also", "always", "never", "still", "already", "usually"]
    /// Past forms without "-ed" ("Aster already sent it", "Aster just went quiet").
    static let irregularPasts: Set<String> = ["went", "took", "found", "sent", "saw", "heard", "lost", "forgot", "broke",
                                              "came", "ran", "wrote", "spoke", "left"]
    /// Pause marks a transcript sets around a vocative (comma, full stop, question or exclamation mark, semicolon,
    /// colon, a dash or an ellipsis). Quotes are not one ("I named it 'Aster'").
    static let pauseMarks: Set<Character> = [",", ".", "?", "!", ";", ":", "\u{2014}", "\u{2013}", "-", "\u{2026}"]

    /// A word of a transcript (lowercased, curly apostrophes straightened, diacritics and quotes around it dropped) and
    /// whether a pause mark sits right before and right after it; r2 fix-up (review #17): and whether a sentence ends
    /// right after it, with a question mark or not.
    struct Word: Equatable, Sendable {
        let text: String
        var pauseBefore: Bool
        var pauseAfter: Bool
        var sentenceEndAfter = false
        var questionAfter = false
    }

    static func words(_ transcript: String) -> [Word] {
        let t = Array(transcript.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
            .folding(options: [.diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX")))
        var out: [Word] = []
        var current = ""
        // Marks since the last word: a pause, a sentence end, a question mark.
        var pause = false
        var end = false
        var question = false
        func markLast() {
            guard !out.isEmpty else { return }
            if pause { out[out.count - 1].pauseAfter = true }
            if end { out[out.count - 1].sentenceEndAfter = true }
            if question { out[out.count - 1].questionAfter = true }
        }
        func emit() {
            let word = current.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            current = ""
            guard !word.isEmpty else { return }
            markLast()
            out.append(Word(text: word, pauseBefore: pause, pauseAfter: false))
            pause = false
            end = false
            question = false
        }
        for (n, ch) in t.enumerated() {
            let before: Character? = n > 0 ? t[n - 1] : nil
            let after: Character? = n + 1 < t.count ? t[n + 1] : nil
            if ch.isLetter || ch.isNumber || ch == "'" {
                current.append(ch)
            } else if ch == "." || ch == "," || ch == ":", before?.isNumber == true, after?.isNumber == true {
                current.append(ch)   // "9.30", "1,000", "9:30" are one word, never a pause
            } else {
                emit()
                if pauseMarks.contains(ch) { pause = true }
                if ch == "?" { question = true }
                // ".", "?" and "!" end a sentence; ".." and "…" are pauses.
                if ch == "?" || ch == "!" || (ch == "." && before != "." && after != ".") { end = true }
            }
        }
        emit()
        markLast()
        return out
    }

    /// r2 fix (review #8, #17): "Aster" is said to Aster, not about it. The name opens the turn (after at most three
    /// openers or hesitations: "Aster, …", "Hey Aster …", "Um, okay, Aster, …") and what follows is not a statement
    /// about Aster ("Aster is the assistant…", "Aster can show my calendar", "Aster told me…"); or it closes the turn
    /// set off by a pause mark ("What's the time, Aster?"). A mention ("Sam, Aster's the assistant…", "ask Aster", "the
    /// Aster app", "Is that Aster?", "Sam, Aster, what do you think?") is not, and neither is a closing name without a
    /// pause mark, which cannot be told from "I told Sam about Aster": the override is a safety net, so it answers only
    /// a clear vocative (the wearer can always say "Aster, …" again).
    /// r2 fix-up (review #17): an auxiliary after the name also opens a question when its sentence ends with "?"
    /// ("Aster is the pharmacy open?", "Aster did Sam call?"; "Aster is the assistant in my glasses." stays a mention),
    /// an adverb after it leads into a request unless a statement verb follows ("Aster just tell me the time" counts,
    /// "Aster just said…" does not), and a closing name after "assistant" is an introduction ("Meet my assistant, Aster").
    static func addressesByName(_ transcript: String) -> Bool {
        var w = words(transcript)
        var i = 0
        while i < w.count, i < 3 {
            if openers.contains(w[i].text) || hesitations.contains(w[i].text) {
                i += 1
            } else if w[i].text == "excuse", i + 1 < w.count, w[i + 1].text == "me" {
                i += 2
            } else {
                break
            }
        }
        if i < w.count, w[i].text == "aster" {
            guard i + 1 < w.count, !w[i].pauseAfter else { return true }
            let next = w[i + 1].text
            if auxiliaries.contains(next) {
                if i + 2 < w.count, questionSubjects.contains(w[i + 2].text) { return true }
                return sentenceIsAQuestion(w, from: i + 1)
            }
            if adverbs.contains(next) {
                guard i + 2 < w.count, !w[i + 1].pauseAfter else { return true }
                return !tellsOfAster(w[i + 2].text)
            }
            return !aboutAster.contains(next)
        }
        while let last = w.last?.text, last == "please" || last == "thanks" { w.removeLast() }
        if w.count >= 2, w[w.count - 2].text == "thank", w[w.count - 1].text == "you" { w.removeLast(2) }
        guard w.count >= 2, let last = w.last, last.text == "aster" else { return false }
        if w.dropLast().last(where: { !hesitations.contains($0.text) })?.text == "assistant" { return false }
        return last.pauseBefore
    }

    /// The sentence that runs on from word `k` ends with a question mark (no sentence mark at all: not a question).
    static func sentenceIsAQuestion(_ w: [Word], from k: Int) -> Bool {
        guard k < w.count else { return false }
        for j in k..<w.count where w[j].sentenceEndAfter { return w[j].questionAfter }
        return false
    }

    /// After "Aster" and an adverb, `word` tells of Aster rather than asks it: a statement verb, an auxiliary, a past
    /// form or a third-person "-s" ("said", "is", "sent", "crashed", "answers"; not "tell", "remind", "there", "guess").
    static func tellsOfAster(_ word: String) -> Bool {
        if aboutAster.contains(word) || auxiliaries.contains(word) || irregularPasts.contains(word) { return true }
        guard word.count >= 4, !word.contains("'") else { return false }
        if word.hasSuffix("ed") { return true }
        return word.hasSuffix("s") && !word.hasSuffix("ss") && !word.hasSuffix("us") && !word.hasSuffix("is")
    }

    /// r2 fix (review #8): requests to stop or be quiet. Said with the name they are the phone's Stop
    /// (`VoiceCommandParser.namedStop`); with or without it, their decline is never answered after all.
    /// r2 follow-up (review #8): and the other usual words for it, which the fix-up's list left to the override ("Aster,
    /// pipe down", "zip it", "enough of that", "that's enough talking").
    static let stopRequests: Set<String> = [
        "stop", "stop it", "stop that", "stop there", "stop right there", "stop talking", "stop speaking", "quiet",
        "be quiet", "silence", "shh", "shush", "hush", "shut up", "that's enough", "thats enough", "that is enough",
        "enough", "not now", "not right now", "never mind", "nevermind",
        "be silent", "pipe down", "zip it", "shut it", "enough of that", "enough talking", "that's enough talking",
        "thats enough talking", "that is enough talking",
    ]
    /// How long a wait is ("hold on a moment", "give me a minute", "be quiet for a sec").
    static let waitLengths = ["a sec", "a second", "a minute", "a moment", "a bit", "a tick", "one sec", "one second",
                              "one minute", "one moment", "one tick", "a few seconds", "a few minutes"]
    /// r2 fix (review #8): requests to wait. Never a Stop (they mean later, not never: a lookup they cut is re-run),
    /// but their decline is never answered after all either. r2 follow-up (review #8): "one minute", "wait up", "bear
    /// with me" and "I need a minute" too.
    static let holdRequests: Set<String> = Set(["hold on", "hang on", "hold up", "wait", "one sec", "one second",
                                                "one moment", "one minute", "just a sec", "just a second",
                                                "just a moment", "just a minute", "just a tick", "not yet",
                                                "hold that thought", "let me think", "let me think about it", "wait up",
                                                "bear with me"]
                                               + waitLengths.map { "give me " + $0 } + waitLengths.map { "i need " + $0 })
    static let quietRequests = stopRequests.union(holdRequests)
    /// r2 fix-up (review #8): words around a request for quiet that do not change what it asks: openers, hesitations,
    /// politeness ("please", "thanks", "all right", "can you", "I said") and how long ("now", "for now", "a moment").
    static let quietSofteners: Set<String> = openers.union(hesitations).union([
        "please", "thanks", "thank you", "cheers", "all right", "just", "fine", "good", "great", "perfect", "cool",
        "lovely", "excuse me", "can you", "could you", "would you", "will you", "you can", "i said", "now", "then",
        "already", "for now", "for today", "for the moment", "to think", "that's fine", "that's good", "that's great",
        "that's perfect", "that's it",
    ]).union(waitLengths).union(waitLengths.map { "for " + $0 })
    private static let longestQuietPhrase = quietRequests.union(quietSofteners)
        .map { $0.split(separator: " ").count }.max() ?? 1

    /// r2 fix-up (review #8): every word belongs to one of `requests` or only softens it, and one request at least is
    /// there ("Aster, thanks, that's enough for now", "please stop", "hold on a moment"). Any other word ("that's enough
    /// salt", "hold on, what time…", "stop the timer") means the turn asks for something else.
    static func onlyAsks(_ words: [String], for requests: Set<String>) -> Bool {
        let w = words.map { isShush($0) ? "shh" : $0 }
        guard !w.isEmpty, w.count <= 20 else { return false }
        // reach[n]: the first n words are softeners only (1), or softeners and a request (2).
        var reach = [Int](repeating: 0, count: w.count + 1)
        reach[0] = 1
        for start in 0..<w.count where reach[start] > 0 {
            for length in 1...min(longestQuietPhrase, w.count - start) {
                let phrase = w[start..<(start + length)].joined(separator: " ")
                if requests.contains(phrase) {
                    reach[start + length] = 2
                } else if quietSofteners.contains(phrase) {
                    reach[start + length] = max(reach[start + length], reach[start])
                }
            }
        }
        return reach[w.count] == 2
    }

    /// "Sh", "Shhhh" and "Sshh" are "shh".
    private static func isShush(_ word: String) -> Bool {
        word.count >= 2 && word.first == "s" && word.last == "h" && word.allSatisfy { $0 == "s" || $0 == "h" }
    }

    /// The turn only asks Aster to be quiet or to wait, in any words (r2 fix-up, review #8). Silence is what it asks
    /// for, so its decline is never answered after all (after a Talk or a bare name too); "hold on, what time is it?"
    /// asks something and is not one.
    static func asksForQuiet(_ transcript: String) -> Bool {
        let words = VoiceCommandParser.normalise(transcript).split(separator: " ").map(String.init)
        return onlyAsks(words.filter { $0 != "aster" }, for: quietRequests)
    }
}

/// The per-turn facts the addressing decisions need (RAM only, bounded; never logged as text).
struct AddressingTurnBook: Equatable, Sendable {
    struct Turn: Equatable, Sendable {
        let item: String
        let startedAt: Double
        /// A deliberate Talk opened this turn (no Aster speech since).
        let inTalkWindow: Bool
        let inFollowUp: Bool
        /// The turn began by talking over Aster's audible reply (barge kind talk_over).
        let talkedOver: Bool
        /// That reply's words so far (the remainder card or the cut note, point 18).
        let cutReply: String?
        /// S1034: the VAD split gap (seconds) its start reported after the turn before, nil when it was no split.
        var splitGap: Double? = nil

        /// The same facts without the reply's words (`forgetWords`).
        var withoutWords: Turn {
            Turn(item: item, startedAt: startedAt, inTalkWindow: inTalkWindow, inFollowUp: inFollowUp,
                 talkedOver: talkedOver, cutReply: nil, splitGap: splitGap)
        }
    }

    struct ResponseItem: Equatable, Sendable {
        let response: String
        let item: String?
    }

    static let capacity = 8

    private(set) var turns: [Turn] = []
    /// The latest bare "Aster": its item and when its speech started.
    private(set) var bareName: Turn?
    /// The response the server created and the wearer item it answers (set at `response.created`).
    private(set) var responseItem: ResponseItem?
    /// Declined items already decided (once per item), and the ones waiting for their transcript.
    private(set) var decided: [String] = []
    private(set) var pending: [String] = []
    /// Declined items whose response still spoke or showed text first (the model replied, then waited): the wearer
    /// already got an answer, so the decline is never overridden (a second answer).
    private(set) var spokeThenWaited: [String] = []
    /// A transcript and its input item.
    struct ItemText: Equatable, Sendable {
        let item: String
        let text: String
    }

    /// r2 fix (review #6, #16): each turn's transcript as it lands (side talk and late lines too), by item, so a
    /// decline is decided from it whenever it is in: before or after the router reports the decline.
    private(set) var transcripts: [ItemText] = []
    /// r2 fix (review #6, #16): declines decided without words (the 2 s wait): their words, landing later, decide
    /// them once more. And the items answered after all: never a second time.
    private(set) var decidedWithoutWords: [String] = []
    private(set) var overridden: [String] = []
    /// The mode whose addressing block went as its own item on this call (no base instructions, point 19).
    var addressingItemKey: String?

    init() {}

    mutating func turnStarted(_ turn: Turn) {
        turns.removeAll { $0.item == turn.item }
        turns.append(turn)
        if turns.count > Self.capacity { turns.removeFirst(turns.count - Self.capacity) }
    }

    func turn(_ item: String?) -> Turn? {
        guard let item else { return nil }
        return turns.last { $0.item == item }
    }

    mutating func responseCreated(_ response: String?, item: String?) {
        responseItem = response.map { ResponseItem(response: $0, item: item) }
    }

    func item(ofResponse response: String?) -> String? {
        guard let response, responseItem?.response == response else { return nil }
        return responseItem?.item
    }

    /// A bare "Aster" was heard for `item`. r2 fix (review #4): one heard late (its words after a newer turn's) never
    /// replaces a later one.
    mutating func noteBareName(item: String?, at t: Double) {
        let name = turn(item) ?? Turn(item: item ?? "", startedAt: t, inTalkWindow: false, inFollowUp: false,
                                      talkedOver: false, cutReply: nil)
        if let latest = bareName, latest.startedAt > name.startedAt { return }
        bareName = name
    }

    /// `item` started within `AddressingRules.bareNameFollowUp` after the bare name's own start (and is not it).
    func afterBareName(_ item: String) -> Bool {
        guard let name = bareName, name.item != item, let t = turn(item) else { return false }
        let gap = t.startedAt - name.startedAt
        return gap > 0 && gap <= AddressingRules.bareNameFollowUp
    }

    /// `response.done` of a response that only called wait_for_user: `spoke` when it still made sound or text.
    mutating func noteDecline(item: String?, spoke: Bool) {
        guard let item, spoke, !spokeThenWaited.contains(item) else { return }
        spokeThenWaited.append(item)
        if spokeThenWaited.count > Self.capacity { spokeThenWaited.removeFirst() }
    }

    func spokeBeforeDecline(_ item: String) -> Bool { spokeThenWaited.contains(item) }

    /// The decline of `item` waits for its transcript.
    mutating func awaitTranscript(_ item: String) {
        guard !decided.contains(item), !pending.contains(item) else { return }
        pending.append(item)
        if pending.count > Self.capacity { pending.removeFirst() }
    }

    func isPending(_ item: String) -> Bool { pending.contains(item) }

    /// `item`'s decline was decided (it stands, or was answered after all).
    func isDecided(_ item: String) -> Bool { decided.contains(item) }

    /// True the first time `item` is decided.
    mutating func decide(_ item: String) -> Bool {
        pending.removeAll { $0 == item }
        guard !decided.contains(item) else { return false }
        decided.append(item)
        if decided.count > 4 * Self.capacity { decided.removeFirst() }
        return true
    }

    /// r2 fix (review #6, #16): a transcript landed for `item` (the latest one counts).
    mutating func noteTranscript(item: String, text: String) {
        transcripts.removeAll { $0.item == item }
        transcripts.append(ItemText(item: item, text: text))
        if transcripts.count > Self.capacity { transcripts.removeFirst(transcripts.count - Self.capacity) }
    }

    func transcript(_ item: String?) -> String? {
        guard let item else { return nil }
        return transcripts.last { $0.item == item }?.text
    }

    /// Next phone build (early crash hunt, addressing-1): "forget this conversation" drops the book's words, each turn's
    /// transcript and the reply a turn talked over, so a decline decided after the forget (its 2 s wait, a renewal swap)
    /// never brings the forgotten answer back as a cut-reply card or note. The ids, times and flags stay: the
    /// conversation goes on.
    mutating func forgetWords() {
        transcripts.removeAll()
        turns = turns.map(\.withoutWords)
        bareName = bareName?.withoutWords
    }

    /// `item`'s decline was decided before its words were in (the 2 s wait).
    mutating func noteDecidedWithoutWords(_ item: String) {
        guard !decidedWithoutWords.contains(item) else { return }
        decidedWithoutWords.append(item)
        if decidedWithoutWords.count > Self.capacity { decidedWithoutWords.removeFirst() }
    }

    /// True once for an item decided without words and not answered after all since: its words, landing now, decide it
    /// once more.
    mutating func decideAgainWithWords(_ item: String) -> Bool {
        guard let i = decidedWithoutWords.firstIndex(of: item) else { return false }
        decidedWithoutWords.remove(at: i)
        return !overridden.contains(item)
    }

    /// `item` was answered after all: never a second time.
    mutating func noteOverridden(_ item: String) {
        guard !overridden.contains(item) else { return }
        overridden.append(item)
        if overridden.count > Self.capacity { overridden.removeFirst() }
    }

    func wasOverridden(_ item: String) -> Bool { overridden.contains(item) }

    /// S1034 fix-up: a request the wearer's own "Aster" ended (`nameEndsRequest`), waiting on the kept reply to the name.
    /// It counts as answered only once that reply made a sound, text or a call; a reply that ends with none of them
    /// (declined, or cut before a sound) leaves the request to the old rescue.
    struct NameEnding: Equatable, Sendable {
        let request: String
        let name: String
        let response: String
    }

    var nameEnding: NameEnding?

    /// r2 fix (review #2): items whose reply the wearer's next turn cut before any sound, text or call.
    private(set) var cutBeforeOutput: [String] = []

    mutating func noteCutBeforeOutput(_ item: String) {
        guard !cutBeforeOutput.contains(item) else { return }
        cutBeforeOutput.append(item)
        if cutBeforeOutput.count > Self.capacity { cutBeforeOutput.removeFirst() }
    }

    func wasCutBeforeOutput(_ item: String) -> Bool { cutBeforeOutput.contains(item) }

    /// r2 fix (review #2): the turn that started just before `item` (nil: none in the book).
    func turn(before item: String) -> Turn? {
        guard let i = turns.lastIndex(where: { $0.item == item }), i > 0 else { return nil }
        return turns[i - 1]
    }

    /// Responses the phone cut before or as they began (the guard, the bare-name cancel): their words never reach
    /// History or RECENT CONVERSATION as something Aster said (S1024 merge with S1023's history).
    private(set) var cutResponses: [String] = []

    mutating func noteCut(_ response: String) {
        guard !cutResponses.contains(response) else { return }
        cutResponses.append(response)
        if cutResponses.count > Self.capacity { cutResponses.removeFirst() }
    }

    func wasCut(_ response: String?) -> Bool { response.map(cutResponses.contains) ?? false }
}
