// Wave 2 capture (C1): the capture phrases, the short replies while a capture card is up, and the `capture_event`
// arguments (docs/wave2/capture-design.md §2.1 and §5.1, with its Critique B2 and B5 and the build plan's corrections).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// - `CaptureVoice.parse`: "Aster, add this to my calendar" / "remind me about this" -> what to add (calendar or
//   reminder), what "this" points at, and the day and time words the wearer added. Anchored phrase shapes only, after up
//   to 3 leading fillers and 2 trailing politeness words are stripped, so "I need to add this to my calendar later" never
//   matches. "It" never matches: "add it to my calendar" is the model's (it may mean an event in the conversation). A
//   tail the one date parser (`ScheduleQueryParser.day` / `.time`) can't read means no match, never "today". Over 120
//   characters is never a capture.
// - Critique B2: a named physical thing ("this poster", "the letter", "what I'm looking at", "what's in front of me") is
//   `.physical`, worth a photo; a bare this/that (or "save the date") is `.bare` and may mean what Aster just said:
//   `CaptureRoute` (CapturePolicy.swift) gives it to the model after a dated answer.
// - Bare "don't let me forget this" / "make sure I don't forget that" stay with auto-learning and the model; only a
//   named thing ("don't let me forget this flyer") is a capture.
// - Precedence: a phone voice command wins (cal m17), except `.look`. VoiceCommandParser also reads the in-front-of-me
//   forms as "what am I looking at" (`overlapsLookCommand`); the capture that claims the turn takes them (C10).
// - `CaptureVoice.command`: the short replies while a capture card is up (the whole utterance): add, pick, all, cancel and
//   undo, each only in its card's context. Who may say them is `CaptureCommandGate`'s rule (CapturePolicy.swift, B5).
// - `CaptureToolArgs`: the `capture_event` arguments, lenient (calendar and camera by default; strings capped). C11's tool
//   path reads them (C13 pins the server schema to match: source words ships, CAP-2).
// CalendarVoice is not edited: this file keeps its own filler lists. Nothing here logs or is hardware-verified.

import Foundation

// MARK: - Intent

/// What the wearer wants added.
enum CaptureWant: String, Equatable, Sendable, CaseIterable {
    case calendar, reminder
}

/// Where the event comes from: what the wearer is looking at, or words (the tool's `source: words`, C11). C11: it travels
/// with the event (CaptureRawEvent, CaptureEvent, the inbox's sealed copy), so what the phone writes and says names where it
/// came from.
enum CaptureSource: String, Codable, Equatable, Sendable, CaseIterable {
    case camera, words
}

/// Critique B2: what "this" points at.
enum CaptureReferent: String, Equatable, Sendable {
    /// A named physical thing (poster, flyer, letter, ticket, sign, screen, "what I'm looking at", "in front of me").
    case physical
    /// A bare this / that / these / those (or one, event, date, appointment, deadline, thing, card, note, page), or no
    /// thing at all ("save the date"): it may mean what Aster just said or showed.
    case bare
}

struct CaptureIntent: Equatable, Sendable {
    var want: CaptureWant
    var referent: CaptureReferent
    /// The wearer's day words ("friday", "next saturday", "tomorrow"); `ScheduleQueryParser.day` reads them.
    var dayWords: String?
    /// The wearer's time words ("9", "half four", "7:30pm"); `ScheduleQueryParser.time` reads them.
    var timeWords: String?
    /// The phrase shape, a log code (`capture_intent {form}`): add_to, put_in, save_to, save_noun, save_the_date, make_event,
    /// add_as_event, calendar_this, remind_about, set_reminder, add_to_reminders, put_in_reminders, dont_forget, make_sure.
    var form: String
    /// The thing is "what's in front of me": VoiceCommandParser reads the same words as `.look`.
    var inFrontOfMe = false
}

// MARK: - Short replies (design §2.1)

/// The capture card on the lens, for the short replies.
enum CaptureCommandContext: Equatable, Sendable {
    case none
    /// The Add card (one event).
    case confirm
    /// The pick card with this many rows (2 or 3).
    case choose(Int)
    /// The Added card, or within the voice Undo window after an add (`undoable`).
    case added(undoable: Bool)
}

enum CaptureCommand: Equatable, Sendable {
    case add
    /// The row, from 0.
    case pick(Int)
    case all
    case cancel
    case undo

    /// Log code (`capture_command {command}`).
    var code: String {
        switch self {
        case .add: return "add"
        case .pick: return "pick"
        case .all: return "all"
        case .cancel: return "cancel"
        case .undo: return "undo"
        }
    }
}

// MARK: - Parser

enum CaptureVoice {
    /// Longer utterances are never a capture (they are about something else).
    static let maxCharacters = 120
    /// Short replies are whole short utterances.
    static let maxCommandCharacters = 48

    /// Stripped from the start, at most `maxLeading` times; longer phrases first ("hey aster" before "aster").
    static let leading = ["hey aster", "ok aster", "okay aster", "aster", "please", "can you", "could you", "would you",
                          "will you", "can i", "i want to", "i'd like to", "id like to", "just", "go ahead and", "quickly",
                          "so", "um", "uh", "erm", "ok", "okay"]
    static let maxLeading = 3
    /// Stripped from the end, at most `maxTrailing` times ("right now" before "now").
    static let trailing = ["please", "thanks", "thank you", "for me", "aster", "right now", "now", "real quick"]
    static let maxTrailing = 2

    // The grammar (design §2.1). D is the thing; its named groups say which kind it is.
    static let weekdays = "(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)"
    /// Nouns after this / that that may name something Aster said or showed (B2: bare).
    static let bareNouns = "ones?|events?|dates?|appointments?|deadlines?|things?|cards?|notes?|pages?"
    /// Nouns that name a physical thing in view (B2: physical).
    static let physicalNouns = "posters?|flyers?|leaflets?|letters?|tickets?|invites?|invitations?|signs?|notices?|"
        + "whiteboards?|boards?|screens?|forms?"
    static let thing = "(?:(?<dem>this|that|these|those)(?: (?<noun>" + bareNouns + "|" + physicalNouns + "))?"
        + "|the (?<named>" + physicalNouns + ")(?: here)?"
        + "|(?<looking>what i'm looking at|what im looking at|what i am looking at)"
        + "|(?<front>what's in front of me))"
    static let calendar = "(?:my|the) (?:google calendar|icloud calendar|calendar|diary|schedule|agenda)"
    static let reminders = "(?:my|the) reminders"

    private struct Form: Sendable {
        let code: String
        let want: CaptureWant
        let pattern: String
        /// A bare thing is the model's (the forget forms).
        let physicalOnly: Bool

        let regex: NSRegularExpression

        init(_ code: String, _ want: CaptureWant, _ pattern: String, physicalOnly: Bool = false) {
            self.code = code
            self.want = want
            self.pattern = pattern
            self.physicalOnly = physicalOnly
            // The tail (day and time words) is checked by `parseTail`, never guessed.
            regex = try! NSRegularExpression(pattern: "^(?:" + pattern + ")(?: (?<tail>.+))?$")
        }
    }

    private static let forms: [Form] = [
        Form("add_to", .calendar, "add " + thing + " to " + calendar),
        Form("put_in", .calendar, "(?:put|stick|pop) " + thing + " (?:in|on|into|onto) " + calendar),
        Form("save_to", .calendar, "save " + thing + " (?:to|in|into|on|onto) " + calendar),
        Form("save_noun", .calendar, "(?:add|save) (?<dem>this|that|these|those) (?<noun>events?|dates?|appointments?|deadlines?)"),
        Form("save_the_date", .calendar, "save the date"),
        Form("make_event", .calendar, "(?:make|create) (?:an |a )?event (?:for|from|of|out of) " + thing),
        Form("add_as_event", .calendar, "add " + thing + " as (?:an |a )?(?:calendar )?event"),
        Form("calendar_this", .calendar, "(?:calendar|diary) (?<dem>this|that)"),
        Form("remind_about", .reminder, "remind me (?:about|of) " + thing),
        Form("set_reminder", .reminder, "(?:set|make|create|add) (?:a |me a )?reminder (?:for|about|of) " + thing),
        Form("add_to_reminders", .reminder, "add " + thing + " to " + reminders),
        Form("put_in_reminders", .reminder, "(?:put|stick|pop) " + thing + " (?:in|into) " + reminders),
        Form("dont_forget", .reminder, "(?:don't|dont|do not) let me forget " + thing, physicalOnly: true),
        Form("make_sure", .reminder, "make sure (?:that )?i (?:don't|dont|do not) forget " + thing, physicalOnly: true),
    ]

    /// The capture ask in `transcript`, or nil (the model handles it).
    static func parse(_ transcript: String) -> CaptureIntent? {
        guard transcript.count <= maxCharacters else { return nil }
        let t = core(transcript)
        guard !t.isEmpty, let intent = match(t) else { return nil }
        // A phone voice command wins (cal m17), except `.look`: the in-front-of-me forms are the capture's once it claims
        // the turn (C10 skips the look command for that turn).
        if let command = VoiceCommandParser.parse(transcript), command != .look { return nil }
        return intent
    }

    /// The capture phrase also reads as VoiceCommandParser's `.look` ("add what's in front of me to my calendar"): a turn
    /// the capture claims skips that command (C10).
    static func overlapsLookCommand(_ transcript: String) -> Bool { parse(transcript)?.inFrontOfMe == true }

    private static func match(_ t: String) -> CaptureIntent? {
        let ns = t as NSString
        for form in forms {
            guard let m = form.regex.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)) else { continue }
            // Only names this form's regex has (the tail group is in every one).
            func group(_ name: String) -> String? {
                guard name == "tail" || form.pattern.contains("(?<" + name + ">") else { return nil }
                let r = m.range(withName: name)
                return r.location == NSNotFound ? nil : ns.substring(with: r)
            }
            var referent = CaptureReferent.bare
            let inFrontOfMe = group("front") != nil
            if inFrontOfMe || group("looking") != nil || group("named") != nil {
                referent = .physical
            } else if let noun = group("noun"), isPhysical(noun) {
                referent = .physical
            }
            // A bare thing in a forget form, or a tail the date parser can't read: this shape doesn't fit; the next
            // one may ("add this deadline" + "to my reminders" is `add_to_reminders`, not a bad tail).
            if form.physicalOnly, referent != .physical { continue }
            var intent = CaptureIntent(want: form.want, referent: referent, dayWords: nil, timeWords: nil, form: form.code,
                                       inFrontOfMe: inFrontOfMe)
            if let tail = group("tail") {
                guard let parsed = parseTail(tail) else { continue }
                intent.dayWords = parsed.day
                intent.timeWords = parsed.time
            }
            return intent
        }
        return nil
    }

    private static let physicalNounRegex = try! NSRegularExpression(pattern: "^(?:" + physicalNouns + ")$")

    static func isPhysical(_ noun: String) -> Bool {
        physicalNounRegex.firstMatch(in: noun, range: NSRange(location: 0, length: (noun as NSString).length)) != nil
    }

    // MARK: Tail

    /// The day and time the wearer added after the phrase: "for friday", "on monday at 9", "tomorrow", "at half four",
    /// "at 9 tomorrow". Nil when the one date parser can't read it (no match, never "today").
    static func parseTail(_ tail: String) -> (day: String?, time: String?)? {
        let day = "(?:(?:for|on) )?(today|tonight|tomorrow|(?:(?:this|next) )?" + weekdays + ")"
        if let m = CalendarVoice.match(day, tail), let d = m[1], dayOK(d) { return (d, nil) }
        if let m = CalendarVoice.match(day + " at (.+)", tail), let d = m[1], let h = m[2], dayOK(d), timeOK(h) { return (d, h) }
        if let m = CalendarVoice.match("at (.+?) " + day, tail), let h = m[1], let d = m[2], dayOK(d), timeOK(h) { return (d, h) }
        if let m = CalendarVoice.match("at (.+)", tail), let h = m[1], timeOK(h) { return (nil, h) }
        return nil
    }

    private static func dayOK(_ words: String) -> Bool {
        guard let spec = ScheduleQueryParser.day(words) else { return false }
        return spec != .none
    }

    private static func timeOK(_ words: String) -> Bool { ScheduleQueryParser.time(words) != nil }

    // MARK: Text

    /// The same steps as `CalendarVoice.core` with this file's own filler lists: lowercase, curly apostrophes
    /// straightened, "a.m." / "p.m." joined, punctuation dropped (":" kept inside a time), "what is" -> "what's", then up to
    /// 3 leading fillers and 2 trailing politeness words stripped.
    static func core(_ transcript: String) -> String {
        var t = transcript.lowercased().replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
        t = t.replacingOccurrences(of: "a.m.", with: "am").replacingOccurrences(of: "p.m.", with: "pm")
        var out = ""
        let chars = Array(t)
        for (i, ch) in chars.enumerated() {
            if ch.isLetter || ch.isNumber || ch == "'" {
                out.append(ch)
            } else if ch == ":" || ch == ".", i > 0, i + 1 < chars.count, chars[i - 1].isNumber, chars[i + 1].isNumber {
                out.append(":")
            } else {
                out.append(" ")
            }
        }
        var s = out.split(separator: " ").joined(separator: " ")
        for (from, to) in [("what is", "what's"), ("whats", "what's")] {
            s = (" " + s + " ").replacingOccurrences(of: " " + from + " ", with: " " + to + " ").trimmingCharacters(in: .whitespaces)
        }
        var stripped = 0
        while stripped < maxLeading, let l = leading.first(where: { s.hasPrefix($0 + " ") }) {
            s = String(s.dropFirst(l.count + 1))
            stripped += 1
        }
        stripped = 0
        while stripped < maxTrailing, let tr = trailing.first(where: { s.hasSuffix(" " + $0) }) {
            s = String(s.dropLast(tr.count + 1))
            stripped += 1
        }
        return s
    }

    // MARK: Short replies

    static let addPhrases: Set<String> = ["yes", "yeah", "yep", "yup", "yes please", "add", "add it", "add that", "add this",
                                          "do it", "go ahead", "ok", "okay", "sure", "confirm", "save it", "put it in",
                                          "yes add it", "yes add that", "yeah add it"]
    static let cancelPhrases: Set<String> = ["no", "nope", "nah", "cancel", "cancel that", "cancel it", "don't", "dont",
                                             "don't add it", "dont add it", "do not add it", "never mind", "nevermind",
                                             "not now", "no thanks", "skip it", "skip that", "leave it"]
    static let undoPhrases: Set<String> = ["undo", "undo that", "undo it", "remove it", "remove that", "take it out",
                                           "take that out", "delete it", "delete that"]
    /// "all" of any pick card.
    static let allPhrases: Set<String> = ["all", "all of them", "add all", "add them all", "add all of them"]
    /// Only on a two-row pick card ("both" of three names two of them).
    static let bothPhrases: Set<String> = ["both", "both of them", "add both", "add both of them"]
    /// Only on a three-row pick card.
    static let allThreePhrases: Set<String> = ["all three", "add all three", "all three of them"]
    /// Row words: cardinals ("two", "2", "number two", "option two") and ordinals ("second", "the second one").
    static let cardinals = [["one", "1"], ["two", "2"], ["three", "3"]]
    static let ordinals = [["first", "1st"], ["second", "2nd"], ["third", "3rd"]]

    /// A short reply to the capture card in `context`; nil when it is not one (the other parsers and the model see it).
    static func command(_ transcript: String, context: CaptureCommandContext) -> CaptureCommand? {
        let t = commandCore(transcript)
        guard !t.isEmpty, t.count <= maxCommandCharacters else { return nil }
        switch context {
        case .none:
            return nil
        case .confirm:
            if addPhrases.contains(t) { return .add }
            if cancelPhrases.contains(t) { return .cancel }
            return nil
        case .choose(let rows):
            guard rows >= 2 else { return nil }
            if let row = pickRow(t) { return row < rows ? .pick(row) : nil }
            if allPhrases.contains(t) { return .all }
            if bothPhrases.contains(t) { return rows == 2 ? .all : nil }
            if allThreePhrases.contains(t) { return rows == 3 ? .all : nil }
            if cancelPhrases.contains(t) { return .cancel }
            return nil
        case .added(let undoable):
            return undoable && undoPhrases.contains(t) ? .undo : nil
        }
    }

    /// The row a pick reply names, from 0 ("2", "number two", "the second one", "add the second one").
    static func pickRow(_ t: String) -> Int? {
        let s = t.hasPrefix("add ") ? String(t.dropFirst(4)) : t
        for row in 0..<3 {
            for c in cardinals[row] where [c, "number " + c, "option " + c].contains(s) { return row }
            for o in ordinals[row] where [o, "the " + o, o + " one", "the " + o + " one"].contains(s) { return row }
        }
        return nil
    }

    /// `VoiceCommandParser.normalise`, then one leading address and up to two trailing politeness words removed.
    static func commandCore(_ transcript: String) -> String {
        var t = VoiceCommandParser.normalise(transcript)
        if let l = ["hey aster", "ok aster", "okay aster", "aster"].first(where: { t.hasPrefix($0 + " ") }) {
            t = String(t.dropFirst(l.count + 1))
        }
        for _ in 0..<2 {
            guard let tr = ["please", "thanks", "thank you", "aster"].first(where: { t.hasSuffix(" " + $0) }) else { break }
            t = String(t.dropLast(tr.count + 1))
        }
        return t
    }
}

// MARK: - Tool arguments (`capture_event`, design §4.3; the server schema lands with C13)

struct CaptureToolArgs: Equatable, Sendable {
    static let titleCap = 60
    static let dayCap = 12
    static let timeCap = 12

    var want: CaptureWant = .calendar
    var source: CaptureSource = .camera
    var title: String?
    var day: String?
    var time: String?

    /// Lenient: missing, unknown or non-text values keep the defaults (calendar, camera); unknown keys are ignored;
    /// strings are trimmed and capped (title 60, day 12, time 12); an empty string is nil. Never fails: the model asked
    /// for a capture, and B2's referent rule (not these arguments) decides whether the camera opens.
    static func parse(_ arguments: String) -> CaptureToolArgs {
        var out = CaptureToolArgs()
        guard case .object(let o)? = JSONValue.decode(Data(arguments.utf8)) else { return out }
        if let raw = word(o["want"]) { out.want = raw == "reminders" ? .reminder : (CaptureWant(rawValue: raw) ?? .calendar) }
        if let raw = word(o["source"]), let source = CaptureSource(rawValue: raw) { out.source = source }
        out.title = text(o["title"], cap: titleCap)
        out.day = text(o["day"], cap: dayCap)
        out.time = text(o["time"], cap: timeCap)
        return out
    }

    private static func word(_ v: JSONValue?) -> String? {
        v?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func text(_ v: JSONValue?, cap: Int) -> String? {
        guard let s = v?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return String(s.prefix(cap)).trimmingCharacters(in: .whitespaces)
    }
}
