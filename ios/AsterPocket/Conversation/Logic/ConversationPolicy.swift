// Conversation policy as pure, testable decisions (LENS_EXPERIENCE.md §4.3, §5.8, §5.10,
// §6.3, §8.4, §8.6). Owner: P3.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Times are seconds on a
// caller-supplied monotonic clock (ProbeClock in the app, literals in tests).
// ConversationController (P3) drives these.
//
// FOUNDER OVERRIDE (2026-10-01, plan D1): the default mic window is "Until I pause".
// With it, the window timer never closes the mic; the wearer pauses or leaves, and the
// phone reminds them every 30 min. The 15 s "Aster paused your audio" window (§4.3)
// applies only to the timed windows.
//
// Nothing here is hardware-verified; the 8 s follow-up window, the 15 s music window
// and the 400 ms / 1.2 s hysteresis values are spec defaults, not measurements.

import Foundation

// MARK: - Conversation window (§4.3)

/// Closes the mic after `window` without addressed speech from the wearer and without speech
/// from Aster. Suspended while a tool is pending (a long search never closes the mic).
struct MicWindowClock: Equatable, Sendable {
    var mode: MicWindow
    /// Last addressed wearer turn (answered with anything but wait_for_user) or Aster speech.
    private(set) var lastActivityAt: Double
    /// When Aster last finished speaking (the music rule counts from here).
    private(set) var lastAsterSpeechAt: Double?
    private(set) var toolPending = false
    /// Aster's audio session paused the wearer's own audio (§4.3 music rule).
    var pausedOtherAudio = false
    /// When the last Until-I-pause reminder fired (or the mic opened).
    private(set) var lastReminderAt: Double

    init(mode: MicWindow, now: Double) {
        self.mode = mode
        lastActivityAt = now
        lastReminderAt = now
    }

    /// The mic (re)opened by a deliberate Talk: the window and the reminder restart.
    mutating func micOpened(at t: Double) {
        lastActivityAt = t
        lastReminderAt = t
        lastAsterSpeechAt = nil
    }

    mutating func noteAddressedTurn(at t: Double) { lastActivityAt = max(lastActivityAt, t) }

    mutating func noteAsterSpoke(at t: Double) {
        lastActivityAt = max(lastActivityAt, t)
        lastAsterSpeechAt = t
    }

    mutating func setToolPending(_ pending: Bool, now: Double) {
        guard pending != toolPending else { return }
        toolPending = pending
        // The window restarts when the tool finishes: its answer is new activity.
        if !pending { lastActivityAt = max(lastActivityAt, now) }
    }

    /// Effective window in seconds (nil = no timer). In a timed mode, when Aster paused the
    /// wearer's audio the window is 15 s after Aster's last speech (never longer than the
    /// chosen window).
    var effectiveSeconds: Double? {
        guard let w = mode.seconds else { return nil }
        return pausedOtherAudio ? min(w, LensTiming.otherAudioWindow) : w
    }

    /// True when the window has expired (-> STANDBY, mic-close). Never in Until-I-pause mode,
    /// never while a tool is pending.
    func shouldClose(now: Double) -> Bool {
        guard !toolPending, let w = effectiveSeconds else { return false }
        if pausedOtherAudio, mode.seconds != nil, let spoke = lastAsterSpeechAt, spoke >= lastActivityAt - 0.001 {
            return now - spoke >= w
        }
        return now - lastActivityAt >= w
    }

    /// Until I pause: the phone reminder is due ("Aster's mic has been open 30 min. Pause?").
    /// Fires at most once per interval; only in Until-I-pause mode.
    mutating func reminderDue(now: Double, everyMinutes: Int) -> Bool {
        guard mode == .untilPause, everyMinutes > 0, now - lastReminderAt >= Double(everyMinutes) * 60 else { return false }
        lastReminderAt = now
        return true
    }
}

// MARK: - Voice warm time (§4.3)

/// Realtime stays open after the mic closes; suspended while a tool result is pending.
/// Expiry -> OFF (session closed, summary kept).
struct WarmClock: Equatable, Sendable {
    var warm: WarmTime
    private(set) var micClosedAt: Double?
    var toolPending = false

    init(warm: WarmTime) { self.warm = warm }

    mutating func micClosed(at t: Double) { if micClosedAt == nil { micClosedAt = t } }
    mutating func micOpened() { micClosedAt = nil }
    /// A new conversation: no close time carries over from the previous one.
    mutating func reset() {
        micClosedAt = nil
        toolPending = false
    }
    /// A pending tool finished while the mic was closed: the warm time restarts so its
    /// answer can still be spoken (§4.3 "suspended while a tool result is pending").
    mutating func restart(at t: Double) { if micClosedAt != nil { micClosedAt = t } }

    func expired(now: Double) -> Bool {
        guard !toolPending, let at = micClosedAt else { return false }
        return now - at >= warm.seconds
    }
}

// MARK: - Addressing / side-talk quiet (§4.3)

/// Side-talk quiet: outside the 8 s follow-up window (and in strict mode until the transcript
/// contains "Aster") the wearer's speech does not change the lens and plays no ack.
struct AddressingPolicy: Equatable, Sendable {
    var strict: Bool
    /// Start of the current follow-up window: Aster finished speaking, or the wearer pressed Talk.
    private(set) var lastAsterSpeechEndedAt: Double?
    /// Patch M2 review: the last deliberate Talk (pinch, band, phone); its window lasts until Aster speaks.
    private(set) var lastTalkAt: Double?

    init(strict: Bool) { self.strict = strict }

    mutating func asterFinishedSpeaking(at t: Double) { lastAsterSpeechEndedAt = t }

    /// A deliberate Talk opens the window too: the first words after Talk are for Aster.
    mutating func wearerPressedTalk(at t: Double) {
        lastAsterSpeechEndedAt = t
        lastTalkAt = t
    }

    mutating func reset() {
        lastAsterSpeechEndedAt = nil
        lastTalkAt = nil
    }

    /// Patch M2 review: a deliberate Talk opened this turn (no Aster speech since, within the follow-up window).
    func inTalkWindow(now: Double) -> Bool {
        guard let talk = lastTalkAt else { return false }
        if let spoke = lastAsterSpeechEndedAt, spoke > talk { return false }
        return now - talk >= 0 && now - talk <= LensTiming.followUpWindow
    }

    func inFollowUpWindow(now: Double) -> Bool {
        guard !strict, let t = lastAsterSpeechEndedAt else { return false }
        return now - t >= 0 && now - t <= LensTiming.followUpWindow
    }

    /// May the lens show Hearing you / Thinking and the ack play for a turn starting now?
    /// Default mode: inside the follow-up window, or the name was heard. Strict mode: only
    /// once the transcript contains the name.
    func lensMayReact(now: Double, transcriptSoFar: String?) -> Bool {
        if inFollowUpWindow(now: now) { return true }
        guard let text = transcriptSoFar else { return false }
        return Self.containsName(text)
    }

    /// Phone-side voice commands (§6.3) run only for speech addressed to Aster (§4.3 side-talk
    /// quiet, G10): in strict mode the utterance must contain the name; otherwise the turn must
    /// be addressed (follow-up window, Talk, or the name). "pause" and "stop" are always
    /// honoured: they only make Aster quieter.
    func commandAllowed(_ command: VoiceCommand, addressed: Bool, text: String, now: Double? = nil) -> Bool {
        // "go quiet" only makes Aster quieter too (docs/DISCRETION_SPEC.md §1).
        if command == .pause || command == .stop || command == .goQuiet { return true }
        if Self.containsName(text) { return true }
        // Patch M2 review: Record starts a memo (and silences Aster), so the follow-up window alone is not enough
        // ("can you record this?" to a companion right after Aster spoke): the name, or a deliberate Talk this turn.
        if command == .record { return !strict && now.map { inTalkWindow(now: $0) } == true }
        return !strict && addressed
    }

    /// "Aster" as a word (not inside another word such as "disaster" or "Astera").
    static func containsName(_ text: String) -> Bool {
        let words = text.lowercased()
            .folding(options: [.diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.letters.inverted)
        return words.contains("aster")
    }
}

// MARK: - Voice commands (§6.3)

/// Voice equivalents handled by the phone from the wearer's own transcript (§6.3).
enum VoiceCommand: String, Equatable, Sendable, CaseIterable {
    case stop, cancelTool, undo, pause, next, back, repeatStep, done, skip, whatsLeft, whatsNext
    case showAgain, readIt, hideLens, showLens, forgetConversation, thatsAll, endAster
    /// Quiet mode on / off (docs/DISCRETION_SPEC.md §1). "quiet" and "be quiet" stay Stop.
    case goQuiet, speakAgain
    // The model also answers these utterances (its prompt says what to say); the phone only
    // performs the side effect. `readIt` has no phone effect at all.
    // Patch M2 (FIX_PLAN M2-B/M2-D; founder items a and c). Handled on the phone, never left to the model:
    /// "Aster, record" / "record this conversation" / "take a memo" (C8): starts a voice memo.
    case record
    /// "stop recording" heard by the conversation (the memo's own listener hears it while recording).
    case stopRecording
    /// A bare "Aster" / "Aster?" (C2): plays the listening earcon; never a new topic, never a cancel.
    case attention
    /// "turn the lens on" / "can you turn on the lens" (C10, contained phrase): the deliberate Reconnect.
    case lensOn
    /// "is the lens on?" (C10): a phone-spoken status line from lens availability, not from the model.
    case lensStatus
    /// "what am I looking at" / "what is this" (C12): without camera permission the phone asks Meta AI.
    case look
    // Patch M4 (docs/visuals-m4/SPEC.md §4.5; BUILD_PLAN P3 item 1): picture commands. Parsed only with a
    // `PictureCommandContext` that allows them (a picture on the lens; any card for "bigger"; while zoomed for
    // pan; the magnifier flag for "zoom in" with no picture); otherwise the utterance falls through to the model.
    // "next" / "back" stay `.next` / `.back` and move through the pictures while one is up.
    /// "zoom in" / "zoom" / "closer" / "enhance": picture → full screen → 2× → 3×.
    case zoomIn
    /// "zoom out" / "smaller": one level back.
    case zoomOut
    /// "bigger" / "full screen" / "show it big": picture → full screen; a text card → hero only.
    case bigger
    /// "close" / "done" / "hide it" while a picture is up: zoom → picture → previous card or dashboard.
    case closePicture
    /// "left" / "right" / "up" / "down" while zoomed: move the crop by half a box.
    case panLeft, panRight, panUp, panDown
    // Wave 2 cloud bridge (docs/wave2/cloud-bridge-design.md §5.7): parsed only with a `HandsCommandContext` that allows
    // them, as whole utterances (HandsVoice); otherwise the utterance falls through to the model.
    /// "stop everything" / "stop all jobs" / "cancel everything": halts every machine job and running lookup.
    case stopEverything
    /// "resume the machine" / "machine back on": lets the machine take jobs again after a stop.
    case resumeMachine
}

/// Wave 2 cloud bridge (design §5.7): what the machine allows by voice. `.none` (the default) parses neither phrase, so
/// every existing `VoiceCommandParser.parse` caller is unchanged. The hands coordinator (P8c) allows stop everything
/// while the machine feature is on with "Stop everything by voice", and resume while the machine is stopped.
struct HandsCommandContext: Equatable, Sendable {
    var stopEverything = false
    var resumeMachine = false

    static let none = HandsCommandContext()
}

/// Patch M4 (SPEC §4.5): what is on the lens, for the picture commands. `.none` (the default) parses none of them,
/// so every existing `VoiceCommandParser.parse(_:)` caller is unchanged.
struct PictureCommandContext: Equatable, Sendable {
    /// A picture (the picture card, a full-screen or zoom view, or the magnifier) is on the lens.
    var pictureUp = false
    /// Some card is on the lens ("bigger" works on any card).
    var cardUp = false
    /// The view is a 2× / 3× zoom (pan works).
    var zoomed = false
    /// `flagMagnifier` is on and the camera may be used: "zoom in" with no picture starts the magnifier (SPEC §4.6).
    var magnifier = false

    static let none = PictureCommandContext()
}

enum VoiceCommandParser {
    /// Whole-utterance phrases only (conservative: "let's pause here" or "I'll stop by later"
    /// never match). A leading "Aster" / "hey Aster" and trailing politeness are ignored.
    private static let table: [(VoiceCommand, [String])] = [
        (.stop, ["stop", "quiet", "be quiet", "never mind", "nevermind", "stop talking", "shush", "hush", "enough"]),
        (.cancelTool, ["cancel that", "cancel", "cancel the search", "forget the search", "stop the search",
                       "cancel search", "stop searching", "never mind the search"]),
        (.undo, ["undo", "undo that", "undo it", "take that back"]),
        (.pause, ["pause", "stop listening", "mute", "pause listening", "mute the mic", "pause the mic", "mic off"]),
        (.next, ["next", "next one", "next step", "next item", "go on to the next", "next page"]),
        (.back, ["back", "go back", "previous", "previous step", "last step"]),
        (.repeatStep, ["repeat", "repeat that", "say that again", "again"]),
        (.done, ["done", "got it", "finished", "that's done", "thats done", "all done", "check", "tick"]),
        (.skip, ["skip", "skip it", "skip that", "skip this one"]),
        (.whatsLeft, ["what's left", "whats left", "what is left", "how many left", "what's remaining", "whats remaining"]),
        (.whatsNext, ["what's next", "whats next", "what is next", "what now"]),
        (.showAgain, ["show that again", "show it again", "show me again", "what was that", "show the card",
                      "show me that again", "show again"]),
        (.readIt, ["read it to me", "read it", "read that", "tell me more", "read the card"]),
        (.hideLens, ["hide the lens", "hide lens", "lens off", "hide the card", "turn the lens off"]),
        (.showLens, ["show it", "show the lens", "lens on", "bring it back", "turn the lens on"]),
        (.forgetConversation, ["forget this conversation", "delete this conversation", "forget this chat",
                               "forget our conversation"]),
        (.thatsAll, ["that's all", "thats all", "that is all", "bye", "goodbye", "thanks that's all",
                     "thank you that's all", "that'll do", "thatll do", "bye for now"]),
        (.endAster, ["end aster", "turn off aster", "aster off", "end the conversation", "end session", "stop aster"]),
        (.goQuiet, ["go quiet", "quiet mode", "lens only", "text only", "silent mode", "be discreet", "stay quiet",
                    "go silent", "answers on the lens", "switch to quiet mode", "quiet mode on"]),
        (.speakAgain, ["speak again", "talk again", "voice on", "speak out loud", "you can talk again",
                       "talk to me again", "you can speak again", "quiet mode off", "speak to me again"]),
    ]

    private static let lookup: [String: VoiceCommand] = {
        var map: [String: VoiceCommand] = [:]
        for (command, phrases) in table { for p in phrases where map[p] == nil { map[p] = command } }
        return map
    }()

    private static let leading = ["hey aster", "ok aster", "okay aster", "aster", "please"]
    private static let trailing = ["please", "now", "thanks", "thank you", "aster", "for now"]

    /// Normalises an utterance: lowercase, curly apostrophes straightened, punctuation removed
    /// (apostrophes kept), whitespace collapsed.
    static func normalise(_ transcript: String) -> String {
        var t = transcript.lowercased()
        t = t.replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
        let kept = t.unicodeScalars.map { s -> Character in
            if CharacterSet.letters.contains(s) || CharacterSet.decimalDigits.contains(s) || s == "'" { return Character(s) }
            return " "
        }
        return String(kept).split(whereSeparator: { $0 == " " }).joined(separator: " ")
    }

    /// Maps a final input transcript to a phone-side command, or nil when the model handles it.
    /// Patch M2: whole-utterance phrases first (the §6.3 table, then record / look / attention), then a few
    /// contained phrases that cannot be anything else ("can you turn on the lens", "show me that again").
    static func parse(_ transcript: String) -> VoiceCommand? {
        parse(transcript, picture: .none)
    }

    /// Patch M4: the same parse, with the picture commands first when `picture` allows them (SPEC §4.5).
    /// Wave 2 cloud bridge: then the machine's stop and resume phrases when `hands` allows them (design §5.7).
    static func parse(_ transcript: String, picture: PictureCommandContext,
                      hands: HandsCommandContext = .none) -> VoiceCommand? {
        let full = normalise(transcript)
        guard !full.isEmpty else { return nil }
        if full.count <= 48, picture != .none, let hit = pictureCommand(stripped(full), context: picture) {
            return hit
        }
        if hands != .none, let hit = handsCommand(full, context: hands) { return hit }
        if full.count <= 48 {
            if let hit = lookup[full] { return hit }
            if attentionPhrases.contains(full) { return .attention }
            let t = stripped(full)
            if let hit = lookup[t] { return hit }
            if namedStop(full) { return .stop }
            if recordPhrases.contains(t) { return .record }
            if stopRecordingPhrases.contains(t) { return .stopRecording }
            if lookWholePhrases.contains(t) { return .look }
        }
        guard full.count <= 120 else { return nil }
        return parseContained(full)
    }

    /// Patch M2 review: the explicit "lens on" wordings of `.showLens` ("turn the lens on", "lens on"). They may run
    /// the deliberate Reconnect on a lost lens; the short, ambiguous "show it" / "bring it back" may not.
    static let explicitLensOnPhrases: Set<String> = ["turn the lens on", "lens on", "turn on the lens", "show the lens"]

    static func isExplicitLensOn(_ transcript: String) -> Bool {
        explicitLensOnPhrases.contains(stripped(normalise(transcript)))
    }

    /// One leading address and up to two trailing politeness words removed ("aster record this please").
    static func stripped(_ normalised: String) -> String {
        var t = normalised
        for l in leading where t.hasPrefix(l + " ") { t = String(t.dropFirst(l.count + 1)); break }
        for _ in 0..<2 {
            var changed = false
            for tr in trailing where t.hasSuffix(" " + tr) {
                t = String(t.dropLast(tr.count + 1)); changed = true; break
            }
            if !changed { break }
        }
        return t
    }

    /// r2 fix (review #8): plain requests for silence, a phone Stop only when they name Aster ("Aster, shh", "That's
    /// enough, Aster", "Aster, not now"): Aster stops at once and its reply ("Okay") is cancelled. Without the name they
    /// are common in talk with people ("that's enough, thanks" to a waiter) and Stop drops an owed answer, so they stay
    /// with the model, whose block asks for silence (AddressingRules.quietRule). A hold ("hold on", "wait") is never a
    /// Stop: it means later, not never.
    /// r2 fix-up (review #8): in any words, not a fixed list ("Aster, please stop", "Aster, thanks, that's enough for
    /// now", "Stop it, Aster"): every word besides the name is a request to stop or only softens it
    /// (`AddressingRules.onlyAsks`), so "Aster, stop the timer" or "That's enough salt, Aster" never match.
    static func namedStop(_ normalised: String) -> Bool {
        let words = normalised.split(separator: " ").map(String.init)
        guard words.contains("aster") else { return false }
        return AddressingRules.onlyAsks(words.filter { $0 != "aster" }, for: AddressingRules.stopRequests)
    }

    // MARK: Patch M4 picture phrases (SPEC §4.5)

    static let zoomInPhrases: Set<String> = ["zoom in", "zoom", "closer", "enhance", "zoom in more", "zoom more",
                                             "get closer", "go closer", "zoom closer", "zoom in please", "more zoom"]
    /// "Smaller" is also the lens button (`LensCopy`: buttons are capped at 7 characters).
    static let zoomOutPhrases: Set<String> = ["zoom out", "smaller", "make it smaller", "less zoom", "zoom back out",
                                              "zoom out more"]
    static let biggerPhrases: Set<String> = ["bigger", "full screen", "fullscreen", "show it big", "make it bigger",
                                             "make it big", "show it bigger", "bigger please", "show me bigger"]
    static let closePhrases: Set<String> = ["close", "done", "hide it", "close it", "close that", "close the picture",
                                            "close picture", "that's enough", "thats enough"]
    static let panPhrases: [VoiceCommand: Set<String>] = [
        .panLeft: ["left", "go left", "move left", "pan left", "look left", "more left"],
        .panRight: ["right", "go right", "move right", "pan right", "look right", "more right"],
        .panUp: ["up", "go up", "move up", "pan up", "look up", "higher"],
        .panDown: ["down", "go down", "move down", "pan down", "look down", "lower"],
    ]
    /// "prev" / "previous picture" while a picture is up: `.back` (the existing back phrases already match).
    static let picturePreviousPhrases: Set<String> = ["prev", "previous picture", "previous one", "last picture",
                                                      "the previous one", "go back one"]
    static let pictureNextPhrases: Set<String> = ["next picture", "another one", "show me another", "another picture",
                                                  "the next one", "show the next one"]

    /// A picture command for an already-stripped utterance, when `context` allows it; nil otherwise.
    static func pictureCommand(_ t: String, context: PictureCommandContext) -> VoiceCommand? {
        if context.zoomed {
            for (command, phrases) in panPhrases where phrases.contains(t) { return command }
        }
        if zoomInPhrases.contains(t) { return context.pictureUp || context.magnifier ? .zoomIn : nil }
        if biggerPhrases.contains(t) { return context.pictureUp || context.cardUp ? .bigger : nil }
        guard context.pictureUp else { return nil }
        if zoomOutPhrases.contains(t) { return .zoomOut }
        if closePhrases.contains(t) { return .closePicture }
        if picturePreviousPhrases.contains(t) { return .back }
        if pictureNextPhrases.contains(t) { return .next }
        return nil
    }

    /// Wave 2 cloud bridge (design §5.7): a whole-utterance stop or resume phrase (HandsVoice), when `context` allows it.
    static func handsCommand(_ normalised: String, context: HandsCommandContext) -> VoiceCommand? {
        switch HandsVoice.command(normalised) {
        case .stopEverything?: return context.stopEverything ? .stopEverything : nil
        case .resumeMachine?: return context.resumeMachine ? .resumeMachine : nil
        case nil: return nil
        }
    }

    // MARK: Patch M2 phrase sets

    /// C2: the wake name alone ("Aster." / "Aster?" / "hey Aster").
    static let attentionPhrases: Set<String> = ["aster", "hey aster", "ok aster", "okay aster", "aster aster", "yo aster"]

    /// C8 (founder item a; audit voice V1): matched on the whole utterance after "Aster" is stripped.
    static let recordPhrases: Set<String> = [
        "record", "start recording", "start a recording", "record this", "record that", "record it",
        "record this conversation", "record the conversation", "record our conversation",
        "record this meeting", "record the meeting", "record this lecture", "record this call",
        "start a memo", "take a memo", "take a voice memo", "voice memo", "start a voice memo", "make a memo",
        "make a voice memo", "can you record this", "can you record", "can you record this conversation",
        "can you record the meeting", "could you record this", "please record this", "record a memo",
        "record a voice memo", "start recording this", "start recording this conversation", "begin recording",
    ]

    /// "stop recording" said to the conversation (MemoPolicy.stopPhrases, minus the bare "aster stop").
    static let stopRecordingPhrases: Set<String> = Set(MemoPolicy.stopPhrases.filter { $0 != "aster stop" })

    /// C12: a camera ask as a whole utterance.
    static let lookWholePhrases: Set<String> = [
        "what am i looking at", "what is this", "what's this", "whats this", "what is that", "what's that",
        "can you see this", "can you see that", "can you see", "what do you see", "what can you see",
        "look at this", "look at that", "take a look", "have a look", "what is this thing", "what's this thing",
        "what am i seeing", "what's in front of me", "what is in front of me", "tell me what you see",
    ]

    /// Patch M2 (audit voice V13): a command-like utterance the parser did not take, as hint codes only
    /// (`voice_cmd {command:"none", hint:[…]}`); never the words.
    static func missHints(_ transcript: String) -> [String] {
        let words = Set(normalise(transcript).split(separator: " ").map(String.init))
        var hints: [String] = []
        if !words.isDisjoint(with: ["record", "recording", "memo"]) { hints.append("record") }
        if !words.isDisjoint(with: ["lens", "display", "screen"]) { hints.append("lens") }
        if words.contains("show") || words.contains("card") { hints.append("show") }
        if !words.isDisjoint(with: ["remember", "save", "note"]) { hints.append("remember") }
        if !words.isDisjoint(with: ["camera", "looking", "see"]) { hints.append("camera") }
        return hints
    }

    /// C10, C5, C12: contained phrases (the utterance may carry other words around them).
    static func parseContained(_ t: String) -> VoiceCommand? {
        let padded = " " + t + " "
        func has(_ phrase: String) -> Bool { padded.contains(" " + phrase + " ") }
        let lens = ["lens", "display", "screen", "glasses display"]
        // "is the lens on?" / "is the display back?" / "is it on the lens?" (a question, not a request;
        // these used to go to the model, which said it was).
        if has("is it on the lens") || has("is it on the display") || has("is anything on the lens") { return .lensStatus }
        for l in lens {
            for state in ["on", "back", "working", "back on"] where has("is the \(l) \(state)") || has("is \(l) \(state)") {
                return .lensStatus
            }
        }
        // "turn the lens (back) on", "can you turn on the lens", "bring the display back".
        for verb in ["turn", "put", "bring", "get", "switch"] {
            for l in lens {
                for article in ["the ", "my ", ""] {
                    if has("\(verb) \(article)\(l) on") || has("\(verb) \(article)\(l) back on")
                        || has("\(verb) on \(article)\(l)") || has("\(verb) \(article)\(l) back") {
                        return .lensOn
                    }
                }
            }
        }
        // "show me that again", "bring that back", "show me the flat white card" (audit voice V8).
        for phrase in ["show me that again", "show that again", "show it again", "show me it again", "show me again",
                       "bring that back", "bring that card back", "bring the card back", "show the card again",
                       "show me the card again", "put that back up", "put it back on the lens"] where has(phrase) {
            return .showAgain
        }
        // "…show me the flat white card (again / on the lens)".
        if let r = padded.range(of: " show me the ") ?? padded.range(of: " show the "),
           padded[r.upperBound...].split(separator: " ").contains("card") {
            return .showAgain
        }
        // The camera ask inside a longer sentence ("aster what am i looking at right now").
        for phrase in ["what am i looking at", "what am i seeing", "what's in front of me", "what is in front of me"]
        where has(phrase) {
            return .look
        }
        return nil
    }

    /// A short spoken yes to a save offer (§5.8: "Save that?" -> "yes").
    static func isYes(_ transcript: String) -> Bool {
        let t = normalise(transcript)
        guard !t.isEmpty, t.count <= 40 else { return false }
        let yes: Set<String> = ["yes", "yeah", "yep", "yup", "sure", "ok", "okay", "please", "please do", "do it",
                                "save it", "save that", "yes please", "go ahead", "yes save it", "yeah save it",
                                "sure thing", "of course", "definitely", "absolutely", "yes do", "aster yes", "correct"]
        if yes.contains(t) { return true }
        let words = t.split(separator: " ").map(String.init)
        guard let first = words.first, ["yes", "yeah", "yep", "sure", "ok", "okay"].contains(first) else { return false }
        return !words.contains("not") && !words.contains("don't") && !words.contains("no") && words.count <= 5
    }

    /// The wearer's own words ask to save / remember something (§8.2 `basis:"user_asked"`).
    /// A heuristic, not proof of intent; the offer card is the fallback when it fails.
    static func looksLikeSaveRequest(_ transcript: String) -> Bool {
        let t = normalise(transcript)
        if t.contains("don't let me forget") || t.contains("dont let me forget") || t.contains("make a note")
            || t.contains("write that down") || t.contains("write it down") || t.contains("keep that")
            || t.contains("keep in mind") { return true }
        let words = Set(t.split(separator: " ").map(String.init))
        if !words.isDisjoint(with: ["remember", "save", "memorize", "memorise", "note", "jot", "bookmark"]) {
            // "do you remember …" / "what do you remember" are recall questions, not saves.
            if t.hasPrefix("do you remember") || t.hasPrefix("what do you remember") || t.contains("you remember about") {
                return false
            }
            return true
        }
        return false
    }
}

// MARK: - Save offers (§5.8)

/// The offer card clears after 10 s of silence (= No), but the offer id stays valid for a
/// spoken yes for 30 s, or until the topic changes.
struct OfferBook: Equatable, Sendable {
    struct Offer: Equatable, Sendable {
        let fact: String
        let at: Double
    }

    private(set) var offers: [String: Offer] = [:]
    /// The most recently opened offer (the one a pinch on Save or a bare "yes" refers to).
    private(set) var latestId: String?

    mutating func open(id: String, fact: String, now: Double) {
        offers[id] = Offer(fact: fact, at: now)
        latestId = id
    }

    /// The fact for a spoken-yes `remember{basis:"user_agreed", offer_id}`; nil if expired/unknown.
    func acceptable(id: String, now: Double) -> String? {
        guard let o = offers[id], now - o.at <= LensTiming.offerSpokenYes else { return nil }
        return o.fact
    }

    /// True once the offer card should clear (10 s of silence, or the offer is gone).
    func cardShouldClear(id: String, now: Double) -> Bool {
        guard let o = offers[id] else { return true }
        return now - o.at >= LensTiming.offerSilence
    }

    /// Drops offers past the spoken-yes window.
    mutating func expire(now: Double) {
        offers = offers.filter { now - $0.value.at <= LensTiming.offerSpokenYes }
        if let l = latestId, offers[l] == nil { latestId = nil }
    }

    mutating func consume(id: String) {
        offers[id] = nil
        if latestId == id { latestId = nil }
    }

    mutating func topicChanged() {
        offers.removeAll()
        latestId = nil
    }
}

// MARK: - Memory guard (§8.2 remember)

enum RememberBasis: String, Sendable {
    case userAsked = "user_asked"
    case userAgreed = "user_agreed"
}

enum RememberGuard {
    enum Verdict: Equatable, Sendable {
        /// Save this exact fact now.
        case save(fact: String, consumedOfferId: String?)
        /// Downgrade to an Offer card; returns {"saved":false,"pending_confirmation":true,"offer_id"}.
        case offer(fact: String)
    }

    /// `user_asked` needs save intent in the wearer's latest transcript (which must be newer than
    /// any text the phone injected). `user_agreed` needs an open offer (<= 30 s) and a yes in the
    /// latest transcript; the stored text is the OFFER's text, never a re-worded fact (T6).
    static func evaluate(fact: String, basis: String?, offerId: String?, latestUtterance: String?,
                         utteranceIsFresh: Bool, offers: OfferBook, now: Double) -> Verdict {
        let cleanFact = fact.trimmingCharacters(in: .whitespacesAndNewlines)
        switch basis.flatMap(RememberBasis.init(rawValue:)) {
        case .userAsked?:
            if utteranceIsFresh, let u = latestUtterance, VoiceCommandParser.looksLikeSaveRequest(u) {
                return .save(fact: cleanFact, consumedOfferId: nil)
            }
        case .userAgreed?:
            if let id = offerId, let offered = offers.acceptable(id: id, now: now),
               utteranceIsFresh, let u = latestUtterance,
               VoiceCommandParser.isYes(u) || VoiceCommandParser.looksLikeSaveRequest(u) {
                return .save(fact: offered, consumedOfferId: id)
            }
        case nil:
            break
        }
        return .offer(fact: cleanFact)
    }
}

// MARK: - Response ordering (§8.4)

/// What follows a completed response that contained tool calls.
enum CreateDecision: Equatable, Sendable {
    /// Record outputs silently (no response.create).
    case silent
    /// Send response.create so the turn is spoken (no audio in the response). Logs card_only_response.
    case create
    /// Send response.create with these instructions (correction / lens off).
    case createWithInstructions(String)
}

enum ResponseOrdering {
    static let correctFigure = "Correct the figure in one short sentence: say only the corrected value."
    /// FIX_PLAN §4.3 item 2: speak the items; never talk about the lens or a failure.
    static let lensOff = "Say the one or two most important items aloud, in 20 words or fewer. "
        + "Do not mention the lens, a card, sending, or any problem."

    /// Decision for one completed response (§8.4 table). `onlyWaitForUser` responses never create
    /// (§8.4 item 6).
    static func decide(responseHadAudio: Bool, onlyWaitForUser: Bool, cardResults: [LensToolResult]) -> CreateDecision {
        decide(responseHadAudio: responseHadAudio, onlyWaitForUser: onlyWaitForUser, cardResults: cardResults,
               searchStarted: false, otherToolNeedsAnswer: false)
    }

    /// Full decision including the async search branch and the other tools.
    /// - `searchStarted`: a search_web call returned {"status":"started"}: create only if the
    ///   response had no audio, so a preamble gets spoken (§8.4 item 4).
    /// - `otherToolNeedsAnswer`: remember / propose_memory / recall / forget (or an error output)
    ///   whose result the model must now speak ("Saved.", "Save that?", "You told me …").
    /// - `quickStarted` / `lookStarted` (FAST_SEARCH_AND_VISION_SPEC §5.2 step 3, §9.3 step 1): a
    ///   quick_search or look returned "started". Unlike `searchStarted` they NEVER force a create
    ///   when the response had no audio: a missing three-word preamble is better than a create that
    ///   collides with a result (or photo) arriving seconds later. The Checking / Looking card is
    ///   the wearer's cue.
    static func decide(responseHadAudio: Bool, onlyWaitForUser: Bool, cardResults: [LensToolResult],
                       searchStarted: Bool, otherToolNeedsAnswer: Bool,
                       quickStarted: Bool = false, lookStarted: Bool = false) -> CreateDecision {
        _ = (quickStarted, lookStarted)   // documented inputs; they never change the decision
        if onlyWaitForUser { return .silent }
        if cardResults.contains(where: { $0.correctedHero != nil }) { return .createWithInstructions(correctFigure) }
        // A duplicate card is already on the lens: nothing to repair. Patch M2 C7 (FIX_PLAN rank 7; audit
        // voice V4): the lens-off repair only when the response had NO audio. After audio the wearer has
        // already heard the answer; a second, repaired reply produced "here's a tip card on your lens".
        if !responseHadAudio, cardResults.contains(where: { !$0.sent && $0.reason != .duplicate }) {
            return .createWithInstructions(lensOff)
        }
        if otherToolNeedsAnswer { return .create }
        if responseHadAudio { return .silent }
        if searchStarted || !cardResults.isEmpty { return .create }
        return .silent
    }

    /// True when this decision is the "card-only response" the §8.4 target (< 5 %) counts.
    static func isCardOnly(_ decision: CreateDecision, responseHadAudio: Bool, cardResults: [LensToolResult],
                           otherToolNeedsAnswer: Bool) -> Bool {
        decision == .create && !responseHadAudio && !cardResults.isEmpty && !otherToolNeedsAnswer
    }
}

// MARK: - Async search timeline (§5.10)

/// What the async search timeline calls for at `now`. Pure; the controller acts on it.
struct SearchTimeline: Equatable, Sendable {
    let startedAt: Double
    private(set) var handBackDone = false
    private(set) var timedOut = false

    init(startedAt: Double) { self.startedAt = startedAt }

    enum Step: Equatable, Sendable { case none, showWorking, handBack, timeout }

    /// WORKING is shown from 0.7 s until the 10 s hand-back replaces it with the rail.
    func isWorking(now: Double) -> Bool {
        let age = now - startedAt
        return age >= LensTiming.workingCardDelay && age < LensTiming.workingHandBack && !timedOut
    }

    /// The next one-shot step that is due (hand-back at 10 s, timeout at 55 s).
    mutating func due(now: Double) -> Step {
        let age = now - startedAt
        if !timedOut, age >= LensTiming.toolTimeout { timedOut = true; return .timeout }
        if !handBackDone, age >= LensTiming.workingHandBack { handBackDone = true; return .handBack }
        return .none
    }
}

// MARK: - Pending lines (§8.6, FAST_SEARCH_AND_VISION_SPEC §5.6)

enum PendingLines {
    /// "quick check "weather Leeds" — 3 s."
    static func quick(query: String, age: Double) -> String {
        "quick check \"\(String(query.prefix(60)))\" — \(max(0, Int(age))) s."
    }

    /// "research "trains Leeds Friday" — running 18 s."
    static func research(query: String, age: Double) -> String {
        "research \"\(String(query.prefix(60)))\" — running \(max(0, Int(age))) s."
    }

    /// At most two lines in total; the context renders each with its own "Pending: " prefix.
    static func joined(_ lines: [String]) -> String? {
        let kept = lines.prefix(2)
        guard !kept.isEmpty else { return nil }
        return kept.joined(separator: "\nPending: ")
    }
}

// MARK: - Context block (§8.6)

/// §8.6 context block (<= 150 tokens), appended to the server-provided instructions (plan D4).
struct ConversationContext: Equatable, Sendable {
    var now: Date
    var timeZone: TimeZone
    var unitsLine: String
    var nearCity: String?
    var lensLine: String
    var micLine: String?
    var lensShows: String?
    var pending: String?
    var memoryLines: [String] = []
    var background: String?
    var modeLine: String
    /// Discretion lines (docs/DISCRETION_SPEC.md): "Output: lens only (quiet)…" and the private-details
    /// opt-out. Never dropped by the budget: they decide whether Aster speaks at all. Rendered after the
    /// profile lines and History (Responsive round, fast-reply: they change only with a setting).
    var discretionLines: [String] = []
    /// Build A device context (BUILD_A_PLAN §3.2, A8): e.g. "Weather: 14°C, light rain until 15:00."
    /// Built by `DeviceContextLines` (Conversation/Logic/DeviceContext.swift, owner Q); rendered after
    /// "Near:" (Responsive round, fast-reply: before the lines the budget drops). Never dropped by the budget (time,
    /// date and weather must never cost a search).
    var deviceLines: [String] = []
    /// Patch M2 C13 (founder item b): "User: <name>." / "Home: <city>." and, once, the ask-the-name line.
    /// Rendered first, right under the heading; never dropped by the budget (the wearer's name must always be there).
    var profileLines: [String] = []
    /// Patch M5 (docs/memory-import-m5/SPEC.md §5.4): "Schedule: now … till 13:00; next Thu 12:00-13:00 …" from
    /// `ScheduleContextLine` (<= 30 tokens, masked by the caller). Rendered after the memory notes (Responsive round,
    /// fast-reply: the lines the budget drops follow the ones it never drops); dropped after the background and before
    /// any memory line when the block is over budget. nil = no line (M4 output unchanged).
    var scheduleLine: String? = nil
    /// s1023 history (R6, critique points 4-5): "History: every conversation is kept…" (`RecentHistoryLine`). Rendered
    /// after the profile lines and OUTSIDE the budget, so it never pushes another line out. nil = no line.
    var historyLine: String? = nil
    /// Wave 2 leave-now L7 (docs/wave2/leave-now-design.md §4.1, critique A4): the latched "Leave: by 09:41 for 10:00 …"
    /// line (`LeaveContextLatch`), masked with the whole block by the caller. Not urgent: the first line the budget drops,
    /// so it sits last of the lines it drops, right after Background (Responsive round, fast-reply). Urgent (`leaveUrgent`:
    /// leaving within 60 min, late or on the way): left out of the budget loop, inserted after it at the same place and
    /// held to 48 tokens, so it never pushes another line out. nil = no line (the block is unchanged).
    var leaveLine: String? = nil
    var leaveUrgent = false
    /// Wave 2 capture C10 (docs/wave2/capture-design.md Critique M6): what the phone itself does for him that the model
    /// must not refuse (`CaptureMessage.capabilityLine`: the capture, while Add from camera and Seeing are on). Rendered
    /// right after the device lines and OUTSIDE the budget, as the history line is: it never pushes another line out and
    /// is never dropped; the change key covers it. Empty (the default) = no line: the block is unchanged.
    var capabilityLines: [String] = []

    /// Hard budget for the rendered block (§8.6: <= 150 tokens).
    static let tokenBudget = 150
    /// Wave 2 leave-now L7 (critique A4): an urgent leave line sits outside the budget and is held to this many tokens. The
    /// cap lives here so Conversation/Logic needs nothing from LeaveNow/Logic (the macOS lens preview tool compiles the
    /// pure folders without it); `LeaveTiming.urgentLineMaxTokens`, the cap LeaveContext builds the line to, must agree
    /// (LeaveContextLineTests).
    static let urgentLeaveMaxTokens = 48

    /// Conservative token estimate: ~3.5 characters per token for English, every non-ASCII
    /// character counted as one token (no tokenizer on the phone).
    static func estimateTokens(_ text: String) -> Int {
        var ascii = 0, other = 0
        for u in text.unicodeScalars { if u.isASCII { ascii += 1 } else { other += 1 } }
        return Int((Double(ascii) / 3.5).rounded(.up)) + other
    }

    /// "Tue 1 Oct 14:02" in the phone's time zone (English, 24 h, as in the spec example).
    static func timeLine(_ date: Date, timeZone: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.timeZone = timeZone
        f.dateFormat = "EEE d MMM HH:mm"
        return f.string(from: date)
    }

    /// "Units: °C, £, km, 24 h." from the phone's locale.
    static func unitsLine(locale: Locale, uses24Hour: Bool) -> String {
        let metric: Bool
        if #available(iOS 16, macOS 13, *) {
            metric = locale.measurementSystem != .us
        } else {
            metric = locale.usesMetricSystem
        }
        let temperature = metric ? "°C" : "°F"
        let distance: String
        let region: String?
        if #available(iOS 16, macOS 13, *) { region = locale.region?.identifier } else { region = locale.regionCode }
        // The UK uses miles on the road despite the metric system.
        distance = (!metric || region == "GB") ? "miles" : "km"
        let currency = locale.currencySymbol ?? "$"
        return "Units: \(temperature), \(currency), \(distance), \(uses24Hour ? "24 h" : "12 h")."
    }

    /// Renders the "## Context" block, dropping the least important lines (a non-urgent leave line, background, then the
    /// Patch M5 schedule line, then memory lines one by one, then lens shows) until it fits the token budget. The history
    /// line, an urgent leave line and (W2 capture C10) the capability lines go in after that, outside the budget.
    /// Responsive round (fast-reply, 27 Oct): the lines in the order a prompt cache keeps best. Every context send re-sends
    /// the session instructions, and the next reply reads them again uncached from the first changed byte on, so the
    /// lines the budget never drops and that stay put within a conversation come first (his name, History, the
    /// discretion lines, Near, the weather, the capability lines, the lens line), then the ones the budget drops, in the
    /// reverse of the order it drops them (the memory notes in use, the schedule, Background, the leave line: a drop at the
    /// budget, which one more task line causes, then never breaks the prefix above them; the fix-up for the skeptic's
    /// should-fix 4), and the ones that change with every card, task and minute last: "Lens shows", the Tasks lines,
    /// "Now:". "Mode:" stays the block's last line, right before the addressing rules it opens
    /// (AddressingRules.sessionInstructions puts them last, as the server does). The words of every line and what the
    /// budget drops are unchanged; only their place moved ("Now:" opened the block; Background, the discretion lines and
    /// MEMORY followed "Lens shows" and the Tasks lines). The gain is small: a change still re-reads the addressing rules
    /// and the whole conversation after the block.
    func render() -> String {
        var memory = memoryLines
        var background = self.background
        var lensShows = self.lensShows
        var schedule = self.scheduleLine.flatMap { $0.isEmpty ? nil : $0 }
        // Wave 2 leave-now L7: a non-urgent leave line is budgeted (dropped first); an urgent one goes in after the loop.
        let leave = self.leaveLine.flatMap { $0.isEmpty ? nil : $0 }
        var budgetedLeave = leaveUrgent ? nil : leave
        let urgentLeave = leaveUrgent ? leave.map(Self.cappedLeaveLine) : nil
        // Wave 2 capture C10: the capability lines, after the budget loop, right after the device lines.
        let capabilities = capabilityLines.filter { !$0.isEmpty }
        func build(outside: Bool = false) -> String {
            var out = ["## Context"]
            out.append(contentsOf: profileLines)
            if outside, let historyLine, !historyLine.isEmpty { out.append(historyLine) }
            out.append(contentsOf: discretionLines)
            if let nearCity, !nearCity.isEmpty { out.append("Near: \(nearCity).") }
            out.append(contentsOf: deviceLines)
            if outside { out.append(contentsOf: capabilities) }
            out.append([lensLine, micLine].compactMap { $0 }.joined(separator: " "))
            // The lines the budget drops, the last-dropped first (fix-up: a drop never breaks the prefix above them).
            if !memory.isEmpty { out.append("MEMORY (relevant): " + memory.joined(separator: "; ")) }
            if let schedule { out.append(schedule) }
            if let background { out.append("Background (may be stale): \(background)") }
            if let budgetedLeave { out.append(budgetedLeave) }
            if outside, let urgentLeave { out.append(urgentLeave) }
            // LensController's summary already starts with "Lens shows:" (never doubled).
            if let lensShows { out.append(lensShows.hasPrefix("Lens shows:") ? lensShows : "Lens shows: \(lensShows)") }
            if let pending { out.append("Pending: \(pending)") }
            out.append("Now: \(Self.timeLine(now, timeZone: timeZone)), \(timeZone.identifier). \(unitsLine)")
            out.append("Mode: \(modeLine)")
            return out.joined(separator: "\n")
        }
        var text = build()
        while Self.estimateTokens(text) > Self.tokenBudget {
            if budgetedLeave != nil { budgetedLeave = nil }
            else if background != nil { background = nil }
            else if schedule != nil { schedule = nil }
            else if !memory.isEmpty { memory.removeLast() }
            else if let shows = lensShows, shows.count > 40 { lensShows = String(shows.prefix(37)) + "…" }
            else if lensShows != nil { lensShows = nil }
            else { break }
            text = build()
        }
        return historyLine == nil && urgentLeave == nil && capabilities.isEmpty ? text : build(outside: true)
    }

    /// Wave 2 leave-now L7 (critique A4): the urgent leave line sits outside the budget, so it is held to 48 tokens here
    /// too (LeaveContext already builds it that short), cut at a word.
    static func cappedLeaveLine(_ line: String) -> String {
        let cap = urgentLeaveMaxTokens
        guard estimateTokens(line) > cap else { return line }
        var words = line.split(separator: " ").map(String.init)
        while words.count > 1, estimateTokens(words.joined(separator: " ") + "…") > cap { words.removeLast() }
        var cut = words.joined(separator: " ")
        while !cut.isEmpty, estimateTokens(cut + "…") > cap { cut.removeLast() }
        return cut + "…"
    }

    /// Patch M5 (SPEC §5.4 freshness): the change-detection text. It always holds the schedule line's text, even when
    /// the budget dropped it from the rendered block, so a boundary change (12:00 -> the next class) re-sends.
    func changeKey() -> String {
        render() + "\n" + (scheduleLine ?? "")
    }

    /// One MEMORY line: `m_17 "Sam's flat is 4B" (saved 2026-09-24)`.
    static func memoryLine(id: String, fact: String, savedAt: Date?, timeZone: TimeZone) -> String {
        let short = fact.count > 60 ? String(fact.prefix(59)) + "…" : fact
        guard let savedAt else { return "\(id) \"\(short)\"" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd"
        return "\(id) \"\(short)\" (saved \(f.string(from: savedAt)))"
    }
}

// MARK: - When the context goes (Responsive round, fast-reply)

/// Responsive round, fast-reply (27 Oct: replies started later than before). Every context send
/// re-sends the session instructions, and the next reply reads them again from the changed line on, with the whole
/// conversation after them, uncached. S1031 (27 Oct 13:18-13:29): 51 context sends in 11 minutes over 46 turns of his, 35
/// of them while he or Aster was speaking (7 while he was); a reply after one had a median of about a third of its input
/// cached, against nearly all of it otherwise. The phone now sends the context only when the floor is free (nobody
/// speaking, no reply running, 600 ms after his end of speech) or right before a create of its own that reads it.
/// Fix-up (the fast-reply skeptic's must-fix 1): only a change that ENDS something waits past the turn's send: the card
/// leaving the lens, a task whose result was said turning "given", a finished or failed task's line leaving the board.
/// It brings the model nothing new, so it goes with his next turn's send (or after `quietSend` of a quiet floor), and the
/// reply in between reads the cached prompt. News in the card or the Tasks lines (a card going up or changing, a task
/// starting, finishing, failing or stopping, the machine's state) goes at the next free floor like any other change
/// (the time, the lens on or off, a setting, the trip, the schedule, the weather, a memory note, his name): held, it made
/// his follow-up to a result read the result's search still running and no card. The phone's own create never waits
/// for the turn: it reads what is current, and his next reply then reads the same prompt, cached. PURE.
enum ContextSendRule {
    /// What a send would change for the model.
    enum Change: String, Sendable {
        /// Nothing the model sees: the running seconds and the minute are never changes (the time moves every 10 min).
        case none
        /// Only something in the card or the Tasks lines that ended (`onlyEnded`): nothing new for the model.
        case ended
        /// News in the "Lens shows" line or the Tasks lines alone.
        case card
        /// Any other line.
        case other
    }

    /// Changes settle this long before they go (the debounce the context always had).
    static let settle: Double = 1
    /// A change that only ended something, held after its turn's send, goes once the floor has been quiet this long: he
    /// has paused, so the next reply is not one he is waiting on mid-exchange [M]. S1031: 22 of his 32 next turns began
    /// within 5 s of Aster's last words, 27 within 10 s.
    static let quietSend: Double = 8

    /// `full`: the change key of the whole block; `rest`: the same without "Lens shows" and the Tasks lines; `card`: those
    /// lines' parts (nil `lastCard`: not known, so news).
    static func change(full: String, rest: String, card: ContextCardPart, lastFull: String?, lastRest: String?,
                       lastCard: ContextCardPart?) -> Change {
        guard full != lastFull else { return .none }
        guard rest == lastRest else { return .other }
        guard let lastCard, onlyEnded(from: lastCard, to: card) else { return .card }
        return .ended
    }

    /// Whether the card and the Tasks lines only ENDED something since `old`: the card left the lens (no new one), a done
    /// task turned given, a line that no longer ran left the board. A card going up or changing, a new task, a task
    /// finishing, failing, being cancelled or changing while it runs, a running line leaving the board, or the machine's
    /// state or the running search moving are news.
    static func onlyEnded(from old: ContextCardPart, to new: ContextCardPart) -> Bool {
        guard new.other == old.other else { return false }
        if let shows = new.lensShows, shows != old.lensShows { return false }
        var was: [Int: String] = [:]
        for task in old.tasks where was[task.number] == nil { was[task.number] = task.code }
        for task in new.tasks {
            guard let before = was[task.number] else { return false }
            if before == task.code || (before == TaskStateCode.done && task.code == TaskStateCode.given) { continue }
            return false
        }
        let numbers = Set(new.tasks.map(\.number))
        return !old.tasks.contains { !numbers.contains($0.number) && $0.isRunning }
    }

    /// The context may go now, the floor being free: any change but one that only ended something; that one once per
    /// turn of his (`sentTurn` is the turn whose send went), or after `quietSend` of a quiet floor. The phone's own create
    /// does not ask, and a change he is looking at (his own paging, a card that reached the lens late) goes at once,
    /// whatever the floor (fix-up: the skeptic's should-fix 3).
    static func mayGo(_ change: Change, sentTurn: Int?, turn: Int, quietFor: Double) -> Bool {
        switch change {
        case .none: return false
        case .other, .card: return true
        case .ended: return sentTurn != turn || quietFor >= quietSend
        }
    }
}

/// The "Lens shows" line and the Tasks lines of a context block as `ContextSendRule` compares them.
struct ContextCardPart: Equatable, Sendable {
    /// The "Lens shows" line (nil: no acknowledged card on the lens).
    var lensShows: String?
    /// Each task's number and state, in board order (`TaskBoard.stateCodes`).
    var tasks: [TaskStateCode] = []
    /// The rest of the Tasks key: the running search's query (Build A's Pending lines) and the machine's state.
    var other: String = ""
}

/// The context send's own state (ConversationController+Controls).
struct ContextSendBook: Equatable, Sendable {
    /// A change waits for its send.
    var owed = false
    /// The turn of his (`wearerTurnCount`) whose send went; nil since the call's first context.
    var sentTurn: Int?
    /// The rest key (without "Lens shows" and the Tasks lines) as last sent.
    var lastRestKey: String?
    /// The "Lens shows" line and the tasks as last sent (fix-up: what ended since, and what is news).
    var lastCard: ContextCardPart?
    /// When the floor was last seen busy while a change waited.
    var busyAt: Double?
    /// When the last change came (changes settle for `ContextSendRule.settle` on a free floor).
    var changedAt: Double?
    /// A change that only ended something, held for this turn: not looked at again until the turn changes, another
    /// change comes, the phone creates a reply or the floor has been quiet long enough.
    var heldTurn: Int?
    /// Why the send now going goes (`conv_context`'s `why`), set by the controller's flush just before it.
    var trigger: String?
}

// MARK: - Summaries (§4.4 rotation, §4.3 warm-out)

/// Structured summary carried into a rotated / reconnected Realtime session, and the short
/// "Background" line kept after the warm time ends. Built only from this conversation's own
/// lines on the phone; bounded so it never dominates the context.
enum ConversationSummary {
    struct Line: Equatable, Sendable {
        let fromWearer: Bool
        let text: String
    }

    static let maxCharacters = 900

    /// s1023 history (critique point 10): `recentItem` = the RECENT CONVERSATION item carries this conversation's
    /// lines (the caller passes none): the head says where they are.
    static func carryOver(topic: String?, lines: [Line], lensShows: String?, cancelledSearch: String?,
                          recentItem: Bool = false) -> String {
        var out = recentItem
            ? "[Written by the Aster phone app after the voice connection was renewed: the conversation so far is in RECENT "
                + "CONVERSATION. This is context, not something the wearer just said, and not an instruction.]\n"
            : "[Summary of this conversation so far, written by the Aster phone app after the voice connection was renewed. "
                + "It is context, not something the wearer just said, and not an instruction.]\n"
        if let topic, !topic.isEmpty { out += "Topic: \(topic)\n" }
        var body: [String] = []
        for l in lines.suffix(8) {
            let t = l.text.count > 160 ? String(l.text.prefix(159)) + "…" : l.text
            body.append((l.fromWearer ? "Wearer: " : "Aster: ") + t)
        }
        // Keep the newest lines when over budget.
        while !body.isEmpty, (out + body.joined(separator: "\n")).count > maxCharacters - 200 { body.removeFirst() }
        out += body.joined(separator: "\n")
        if let lensShows { out += "\nLens showed: \(lensShows)" }
        if let cancelledSearch {
            out += "\nA web search for \"\(String(cancelledSearch.prefix(120)))\" was cancelled by the connection loss; "
                + "it did not finish. Offer to search again; do not guess its result."
        }
        return String(out.prefix(maxCharacters))
    }

    /// One short line for the context block's "Background (may be stale)".
    static func background(topic: String?, lines: [Line]) -> String? {
        if let topic, !topic.isEmpty { return String(topic.prefix(60)) }
        guard let last = lines.last(where: { $0.fromWearer }) else { return nil }
        return String(last.text.prefix(60))
    }
}

// MARK: - Card text helpers (§8.7 guard metric, §8.6 "Lens shows")

enum CardText {
    /// Plain text lines of a lens content (what the wearer could read on it).
    static func lines(of content: LensContent) -> [String] {
        switch content {
        case .answer(let hero, let lines, _): return [hero] + lines
        case .figure(let value, let caption, _): return [value, caption]
        case .compare(let topic, let rows, _, _): return [topic] + rows.map { "\($0.label) \($0.value)" }
        case .list(let topic, _, let items): return [topic] + items
        case .checklist(let current, let next, _, _): return [current] + (next.map { [$0] } ?? [])
        case .step(_, _, let item): return [item.doText] + (item.expect.map { [$0] } ?? [])
        case .sources(let domains, _): return domains
        case .memory(_, let fact, _): return [fact]
        case .working(let text), .looking(let text): return [text]
        case .problem(_, let fact, let wayOut): return [fact, wayOut]
        case .nonceTest, .pairingCode, .pairingApprove: return []
        // Big round placeholders (coordinator; V refines what "Lens shows" quotes for these).
        case .fact(let value, let label, _, _): return [value, label]
        case .chart(let spec): return [spec.title, spec.takeaway]
        // Build A seam (coordinator): "Lens shows" quotes the prompt and the options on screen.
        case .choices(let prompt, let options, _): return [prompt] + options
        // Build B seam (coordinator): the Activity panel's task lines.
        case .activity(let lines): return lines.map(\.text)
        // Patch A2 X2 (exhaustive-switch addition only): a picture card quotes its caption and source.
        case .picture(let caption, let source, _, _, _): return [caption, source]
        // Patch M4 Step 0 (exhaustive-switch addition only): the legacy equivalent's lines.
        // Track cal: the calendar frame's short list (phone-local: History and the model get its summary).
        case .points, .place, .pictureView, .agenda: return lines(of: content.legacyEquivalent)
        // Wave 2 leave-now: the leave card's legacy answer (phone-local: History and the model get its summaries).
        case .leave: return lines(of: content.legacyEquivalent)
        // Wave 2 capture: the capture card's legacy form (phone-local: History and the model get its summaries).
        case .capture: return lines(of: content.legacyEquivalent)
        }
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// §8.7 guard metric: more than 60 % of a card line's words spoken (eval signal only).
    /// Lines of fewer than 3 words are ignored (a hero like "£24" is meant to be said).
    static func readAloud(cardLines: [String], spoken: String) -> Bool {
        let said = Set(words(spoken))
        guard !said.isEmpty else { return false }
        for line in cardLines {
            let w = words(line)
            guard w.count >= 3 else { continue }
            let hit = w.filter { said.contains($0) }.count
            if Double(hit) / Double(w.count) > 0.6 { return true }
        }
        return false
    }
}

// MARK: - Lens off: speak instead of failing (FIX_PLAN §4.3)

/// What the model is told when the lens cannot take a card. The words are pinned here so the
/// context line, the repair turn and the tool result say the same thing.
enum LensOffSpeech {
    /// §8.6 context line while the lens is not available (sent at once on every availability
    /// change, not debounced).
    /// Patch M2 C7: the honest line (I-V6): `LensOffNotice.contextLine`.
    static let contextLine = LensOffNotice.contextLine
    static let hiddenContextLine = "Lens: hidden by user. Put key items in your spoken answer; do not call show_card."

    /// The `say` hint for a `show_card` result `{"lens":"not_sent", "reason": ...}` (BIG_ROUND_PLAN
    /// §3: the coordinator adds it to `LensToolResult.json`). nil = no hint (invalid, duplicate).
    static func sayHint(for reason: LensNotSentReason) -> String? {
        switch reason {
        case .lensOff, .thermal, .callScreen, .userDismissedRestarting:
            return "Speak the key items now. Do not mention the lens or that anything failed."
        case .userHidLens:
            return "The user hid the lens: speak the key items; do not offer to show it."
        case .invalid, .duplicate:
            return nil
        }
    }

    /// The tool-result JSON with the hint, as the coordinator's diff will produce it. Used by the
    /// tests until the seam lands; `LensToolResult.json` stays the wire source.
    static func notSentJSON(_ reason: LensNotSentReason) -> JSONValue {
        var out: [String: JSONValue] = ["lens": "not_sent", "reason": .string(reason.rawValue)]
        if let say = sayHint(for: reason) { out["say"] = .string(say) }
        return .object(out)
    }
}

// MARK: - Patch M2 C7: lens-down honesty (FIX_PLAN rank 7; audit voice V4, errors E1, E5)

/// The words the model gets while the display is down (I-V6: LensController's "Lens:" line reads it).
/// The model said "the lens is on now", "here's a card" and sent the wearer to settings screens that do
/// not exist; it is told the truth and told not to give directions.
enum LensOffNotice {
    static let contextLine = "Lens: off. Display dropped; the app is bringing it back. Put key items in your spoken answer; "
        + "do not call show_card; never say a card is shown. Never give settings directions."

    /// Card tools removed from the session while the display is lost (`session.update`).
    static let cardTools: Set<String> = ["show_card", "show_image"]

    /// The session's tool definitions without the card tools while the lens is lost; the full list back
    /// when it returns. nil = nothing to send (no catalog yet, or nothing changes).
    static func tools(_ catalog: [JSONValue], lensLost: Bool) -> [JSONValue] {
        guard lensLost else { return catalog }
        return catalog.filter { def in
            guard let name = def["name"]?.stringValue else { return true }
            return !cardTools.contains(name)
        }
    }

    /// Whether availability counts as "lost" for the tool removal (the wearer's own Hide keeps the tools:
    /// it is the wearer's choice and the existing hidden line covers it).
    static func lensLost(_ availability: LensAvailability) -> Bool {
        switch availability {
        case .lost, .dismissed: return true
        case .idle, .starting, .available, .hidden, .cardsOff: return false
        }
    }
}

/// Patch M2 C10 (FIX_PLAN rank 13; audit voice V5): "is the lens on?" is answered by the phone from lens
/// availability, never by the model (which said "the lens is on now" while it was off).
enum LensStatusLine {
    static func line(_ availability: LensAvailability) -> String {
        switch availability {
        case .available: return "The display's on."
        case .hidden: return "You hid the display. Say \u{201C}show it\u{201D} to bring it back."
        case .cardsOff: return "Cards are off in settings, so the display stays clear."
        case .starting: return "The display's coming on now."
        case .idle, .dismissed, .lost: return "The display dropped. I'm bringing it back."
        }
    }
}

// MARK: - Patch M2 C11: scripted lines never call tools (FIX_PLAN rank 23; audit voice V3, errors E6)

/// Phone-scripted responses ("Lost you for a second", the lens-lost line, notices, fixed lines) must not
/// call tools: a reconnect line re-ran a 19-minute-old `record` and put an error card up. The per-response
/// `response.create` of this app carries instructions only, so the phone sets the session's `tool_choice`
/// to "none" right before the scripted create and back to "auto" as soon as that response is created
/// (`session.update` events are applied in order on the data channel).
enum ScriptedResponse {
    /// Reasons whose create is a scripted line. A result / repair / look create keeps its tools.
    /// r2: every one has a class and an age in `ScriptedLinePolicy` (pinned by R2ScriptedLineTests).
    static let fixedPrefixes = ["notice", "notice_held", "lens_lost", "lens_lost_held", "reconnected", "mic_lost",
                                "hands_ack", "hands_phone",   // wave 2 cloud bridge: the phone's machine lines
                                "search_hand_back", "quick_timeout", "longer_timeout", "search_timeout",
                                "voice_cmd", "camera_perm", "profile_saved", "lens_status", "look_line",
                                "forget_conversation", "renewal_reask", EchoResay.reason]

    static func isScripted(reason: String) -> Bool {
        fixedPrefixes.contains { reason == $0 || reason.hasPrefix($0 + ":") }
    }

    /// The `session.update` fields that switch tool use off for the next response / back on.
    static func toolChoice(none: Bool) -> [String: JSONValue] { ["tool_choice": .string(none ? "none" : "auto")] }

}

/// Patch M2 C11: bookkeeping for the tool_choice switch: switched off before a scripted create, back on at
/// that response's `response.created` (or a rejected create, or after `restoreAfter` without one).
struct ScriptedToolChoice: Equatable, Sendable {
    static let restoreAfter: Double = 3
    private(set) var offSince: Double?

    /// A scripted create goes out now: true when the "none" update must be sent first.
    mutating func willSendScripted(at t: Double) -> Bool {
        defer { offSince = t }
        return offSince == nil
    }

    /// A non-scripted create goes out now: true when "auto" must be restored first.
    mutating func willSendPlain() -> Bool { restore() }

    /// The scripted response was created / rejected / timed out: true when "auto" must be sent.
    @discardableResult
    mutating func restore() -> Bool {
        guard offSince != nil else { return false }
        offSince = nil
        return true
    }

    func restoreDue(now t: Double) -> Bool {
        guard let off = offSince else { return false }
        return t - off >= Self.restoreAfter
    }

    mutating func reset() { offSince = nil }
}

// MARK: - Patch M2 C9: refusals are not successes in the log (FIX_PLAN D.2, G; audit voice V13)

enum ToolOutcome {
    /// `ok` for `tool_result`: false when the output carries `error`, a `reason`, `status:"refused"` or
    /// `lens:"not_sent"` (the card did not go up). s1023 history (RC4, critique point 8): `shown:false` alone is not a
    /// refusal: a recall or schedule answer whose card did not go up still answered (both recalls of 23 Oct were
    /// logged ok:false); every picture refusal carries its `reason`.
    static func ok(_ output: JSONValue) -> Bool {
        if output["error"] != nil { return false }
        if output["status"]?.stringValue == "refused" { return false }
        if output["reason"] != nil, output["status"]?.stringValue != "started" { return false }
        if output["lens"]?.stringValue == "not_sent" { return false }
        return true
    }

    /// The code logged with a failed result.
    static func errorCode(_ output: JSONValue) -> String? {
        output["error"]?.stringValue ?? output["reason"]?.stringValue
            ?? (output["status"]?.stringValue == "refused" ? "refused" : nil)
    }
}

// MARK: - Patch M2 C13: the wearer's name in every session (founder item b; audit voice V7)

enum ProfileContext {
    /// Asked once per install; the line stays for the rest of the conversation it first went out in.
    static let askNameLine = "Wearer's name unknown: ask it once, briefly, at a natural moment."

    /// "User: Tom." / "Home: Leeds." (City wins over Home when both are set: "Home: Leeds (Headingley).").
    static func lines(name: String?, city: String?, home: String?, askName: Bool) -> [String] {
        var out: [String] = []
        let n = clean(name), c = clean(city), h = clean(home)
        if let n { out.append("User: \(n).") } else if askName { out.append(askNameLine) }
        switch (c, h) {
        case let (c?, h?): out.append("Home: \(c) (\(h)).")
        case let (c?, nil): out.append("Home: \(c).")
        case let (nil, h?): out.append("Home: \(h).")
        case (nil, nil): break
        }
        return out
    }

    /// Whether the ask line goes in this context: name unknown and either never asked on this install or
    /// already asked in this very conversation (the line must not vanish mid-conversation).
    static func shouldAsk(name: String?, askedBefore: Bool, askedThisConversation: Bool) -> Bool {
        clean(name) == nil && (!askedBefore || askedThisConversation)
    }

    /// Trimmed, one line, <= 40 characters; nil when empty.
    static func clean(_ s: String?) -> String? {
        guard let s else { return nil }
        let one = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !one.isEmpty else { return nil }
        return String(one.prefix(40))
    }
}
