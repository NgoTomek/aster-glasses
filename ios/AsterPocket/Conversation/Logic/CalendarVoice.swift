// Track cal (s1023 C1): the calendar by voice (docs/s1023/cal-design.md §2.1, §2.3 with its Critique B1-B3, M8-M11,
// m17, m22).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// The case: "Can you pull up a calendar for me?" -> "I can't pull up your phone's calendar". The session had no
// `schedule` tool (import was off) and nothing on the phone recognised the ask. This file holds the pure parts:
// - `CalendarVoice.parse`: the wearer's words -> a phrase SHAPE (an explicit "pull up / show my calendar", or a day /
//   week / next / free question) and the `schedule` tool arguments it means. Dates are never worked out here: the
//   day words go through `ScheduleQueryParser.resolve`, the one date parser (Critique M11). Anchored phrases only, so
//   "I need to pull up my calendar later" never matches; ordinals, months and spans are left to the model (m24).
// - `CalendarRoute`: who answers. An explicit show is the phone's in every session; a question is the model's when
//   `schedule` is pinned (it calls the tool, whose phone side shows the frame), else the phone's.
// - `CalendarTurnBook`: one frame per request per wearer turn, claimed BEFORE any await (B1); a `schedule` call that
//   streamed first owns the turn (the phone never overrides a model that already acted); the loser is silent.
// - `CalendarSpeech`: the phone's own short line (never a title while the frame is up), the tool notes and the access
//   lines. `CalendarImportWire`: `import:"on"` for the calendar alone (the live backend pins `schedule` with it).
// - `CalendarBatch` (M10): several `schedule` calls in one response give ONE frame.
// Nothing here logs or is hardware-verified.

import Foundation

// MARK: - Intent

struct CalendarIntent: Equatable, Sendable {
    enum Form: String, Equatable, Sendable {
        /// "pull up / show / open my calendar", "what does my day look like": the phone always shows it.
        case show
        /// "what's on tomorrow", "am I free at 3", "what's my next class".
        case question
    }

    var form: Form
    /// The `schedule` arguments the words mean (day words only; `ScheduleQueryParser.resolve` turns them into dates).
    var args: ScheduleToolArgs
    /// Log code: today, tomorrow, weekday, next_weekday, week, next_week, now, time, next.
    var range: String
}

enum CalendarVoice {
    /// Longer utterances are never a calendar ask (they are about something else).
    static let maxCharacters = 120

    static let leading = ["hey aster", "ok aster", "okay aster", "aster", "so", "um", "uh", "erm", "and", "please",
                          "can you", "could you", "would you", "will you", "can i", "could i", "let me", "i want to",
                          "i'd like to", "id like to", "i wanna", "just", "quickly", "now"]
    static let trailing = ["please", "thanks", "thank you", "for me", "aster", "real quick"]

    static let things = "(calendar|diary|agenda|schedule|timetable)"
    static let weekdays = "(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)"
    /// R: an optional range after the shape ("for tomorrow", "on friday", "next week").
    static let range = "(?:(?:for|on) )?(today|tonight|tomorrow|this week|the week|next week|(?:(?:next|this) )?" + weekdays + ")"
    /// T: a time ScheduleQueryParser.time reads ("3", "3pm", "15:30", "half four", "noon").
    static let time = "(\\d{1,2}(?::\\d{2})? ?(?:am|pm)?|\\d{1,2} o'clock|noon|midday|midnight|half (?:past )?\\w+|"
        + "quarter (?:past|to) \\w+|(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)(?: (?:am|pm|o'clock))?)"
    /// "next X": the timetable words ask for classes; the generic ones ask for anything next.
    static let nextWords = "(class|lecture|lab|seminar|tutorial|practical|workshop|lesson|meeting|event|appointment|thing|one)"
    static let genericNext: Set<String> = ["meeting", "event", "appointment", "thing", "one"]

    /// The calendar ask in `transcript`, or nil (the model handles it).
    static func parse(_ transcript: String) -> CalendarIntent? {
        let t = core(transcript)
        guard !t.isEmpty, transcript.count <= maxCharacters else { return nil }
        // Explicit show.
        for pattern in ["(?:pull|bring|put|get|call) up (?:my |the |a )?" + things + "(?: " + range + ")?",
                        "(?:show|open|display|check|see) (?:me )?(?:my |the )?" + things + "(?: " + range + ")?",
                        "(?:my|the) " + "(calendar|diary|agenda)" + "(?: " + range + ")?",
                        "what's (?:on |in )?my " + things + "(?: " + range + ")?",
                        "look at my " + "(calendar|diary|agenda|schedule)" + "(?: " + range + ")?"] {
            if let m = match(pattern, t) { return showIntent(range: m[2]) }
        }
        if let m = match("(?:show|open|display|check) (?:me )?(?:my |the )?(day|week)", t) {
            return m[1] == "week" ? CalendarIntent(form: .show, args: ScheduleToolArgs(ask: .week), range: "week")
                                  : CalendarIntent(form: .show, args: ScheduleToolArgs(ask: .day, day: "today"), range: "today")
        }
        if let m = match("what does (?:my )?(day|week|today|tomorrow|" + weekdays + ") look like", t), let word = m[1] {
            if word == "week" { return CalendarIntent(form: .show, args: ScheduleToolArgs(ask: .week), range: "week") }
            return showIntent(range: word == "day" ? "today" : word)
        }
        // Questions about a day or the week: "on" or a range (m17: "what do I have" alone never matches).
        if let m = match("what's on " + range, t), let r = m[1] { return question(range: r) }
        if let m = match("what (?:have i got|do i have|have i) (on)?(?: ?" + range + ")?", t), m[1] != nil || m[2] != nil {
            return question(range: m[2] ?? "today")
        }
        if let m = match("(?:is there )?anything on " + range, t), let r = m[1] { return question(range: r) }
        if let m = match("do i have anything (on)?(?: ?" + range + ")?", t), m[1] != nil || m[2] != nil {
            return question(range: m[2] ?? "today")
        }
        if let m = match("is (my day|today|tomorrow|my week) free", t), let word = m[1] {
            if word == "my week" { return CalendarIntent(form: .question, args: ScheduleToolArgs(ask: .week), range: "week") }
            return question(range: word == "tomorrow" ? "tomorrow" : "today")
        }
        // Free / busy at a time (the range may come before or after the time).
        if let m = match("(?:am i (?:free|busy)|do i have anything(?: on)?) at " + time + "(?: " + range + ")?", t) {
            return freeIntent(time: m[1], range: m[2])
        }
        if let m = match("am i (?:free|busy) " + range + " at " + time, t) { return freeIntent(time: m[2], range: m[1]) }
        if let m = match("am i (?:free|busy)(?: " + range + ")?(?: now| right now)?", t) {
            if let r = m[1] { return question(range: r) }
            return CalendarIntent(form: .question, args: ScheduleToolArgs(ask: .free), range: "now")
        }
        // Next / now.
        if let m = match("(?:what's|when's) (?:my|the) next " + nextWords, t), let word = m[1] {
            return nextIntent(word)
        }
        if match("what's (?:up )?next (?:on my (?:calendar|schedule|timetable|agenda|diary)|today)", t) != nil {
            return CalendarIntent(form: .question, args: ScheduleToolArgs(ask: .next), range: "next")
        }
        if match("where (?:am i (?:meant|supposed) to be|should i be)(?: now| right now)?", t) != nil {
            return CalendarIntent(form: .question, args: ScheduleToolArgs(ask: .now), range: "now")
        }
        return nil
    }

    // MARK: Building intents

    static func showIntent(range r: String?) -> CalendarIntent {
        guard let r else { return CalendarIntent(form: .show, args: ScheduleToolArgs(ask: .day, day: "today"), range: "today") }
        var intent = question(range: r)
        intent.form = .show
        return intent
    }

    /// A day / week question for the range words ("tomorrow", "next friday", "this week").
    static func question(range r: String) -> CalendarIntent {
        let words = r.hasPrefix("for ") || r.hasPrefix("on ") ? String(r.split(separator: " ", maxSplits: 1)[1]) : r
        switch words {
        case "today", "tonight":
            return CalendarIntent(form: .question, args: ScheduleToolArgs(ask: .day, day: "today"), range: "today")
        case "tomorrow":
            return CalendarIntent(form: .question, args: ScheduleToolArgs(ask: .day, day: "tomorrow"), range: "tomorrow")
        case "this week", "the week":
            return CalendarIntent(form: .question, args: ScheduleToolArgs(ask: .week), range: "week")
        case "next week":
            // "next monday" never means today, so this is always the following week (ScheduleQueryParser rule).
            return CalendarIntent(form: .question, args: ScheduleToolArgs(ask: .week, day: "next monday"), range: "next_week")
        default:
            let next = words.hasPrefix("next ")
            return CalendarIntent(form: .question, args: ScheduleToolArgs(ask: .day, day: words),
                                  range: next ? "next_weekday" : "weekday")
        }
    }

    static func freeIntent(time t: String?, range r: String?) -> CalendarIntent? {
        guard let t, ScheduleQueryParser.time(t) != nil else { return nil }
        var day: String?
        if let r {
            let q = question(range: r)
            guard q.args.ask == .day else { return nil }
            day = q.args.day
        }
        return CalendarIntent(form: .question, args: ScheduleToolArgs(ask: .free, day: day, time: t), range: "time")
    }

    static func nextIntent(_ word: String) -> CalendarIntent {
        let query: String? = genericNext.contains(word) ? nil : (word == "lesson" ? "class" : word)
        return CalendarIntent(form: .question, args: ScheduleToolArgs(ask: .next, query: query), range: "next")
    }

    // MARK: Text

    /// Lowercase, curly apostrophes straightened, "a.m." / "p.m." joined, punctuation dropped (":" kept inside a time),
    /// contractions unified ("what is" -> "what's"), fillers and politeness stripped.
    static func core(_ transcript: String) -> String {
        var t = transcript.lowercased().replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
        t = t.replacingOccurrences(of: "a.m.", with: "am").replacingOccurrences(of: "p.m.", with: "pm")
        var out = ""
        let chars = Array(t)
        for (i, ch) in chars.enumerated() {
            if ch.isLetter || ch.isNumber || ch == "'" {
                out.append(ch)
            } else if (ch == ":" || ch == "."), i > 0, i + 1 < chars.count, chars[i - 1].isNumber, chars[i + 1].isNumber {
                out.append(":")
            } else {
                out.append(" ")
            }
        }
        var s = out.split(separator: " ").joined(separator: " ")
        for (from, to) in [("what is", "what's"), ("whats", "what's"), ("when is", "when's"), ("whens", "when's"),
                           ("what've", "what have"), ("i've got", "have i got")] {
            s = (" " + s + " ").replacingOccurrences(of: " " + from + " ", with: " " + to + " ")
                .trimmingCharacters(in: .whitespaces)
        }
        var changed = true
        while changed {
            changed = false
            for l in leading where s.hasPrefix(l + " ") {
                s = String(s.dropFirst(l.count + 1))
                changed = true
            }
            for tr in trailing where s.hasSuffix(" " + tr) {
                s = String(s.dropLast(tr.count + 1))
                changed = true
            }
        }
        return s
    }

    /// Full match of `pattern` on `text` (anchored), with its capture groups (nil when a group did not take part).
    static func match(_ pattern: String, _ text: String) -> [String?]? {
        guard let re = try? NSRegularExpression(pattern: "^(?:" + pattern + ")$") else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
    }
}

// MARK: - Route

enum CalendarRoute {
    enum Decision: Equatable, Sendable {
        case phone(String)
        case model(String)
        case none(String)

        var why: String {
            switch self {
            case .phone(let w), .model(let w), .none(let w): return w
            }
        }
    }

    /// The `AddressingPolicy.commandAllowed` rule for an ordinary command: the name, or a non-strict addressed turn.
    static func addressedEnough(strict: Bool, containsName: Bool, addressed: Bool) -> Bool {
        containsName || (!strict && addressed)
    }

    /// Who answers this turn's calendar ask (Critique B1: a turn already claimed has its answer).
    static func decide(_ intent: CalendarIntent, schedulePinned: Bool, claimed: Bool) -> Decision {
        if claimed { return .none("already_shown") }
        if intent.form == .show { return .phone("explicit") }
        return schedulePinned ? .model("schedule_pinned") : .phone("schedule_not_pinned")
    }
}

// MARK: - Turn book (Critique B1, M10)

struct CalendarTurnBook: Equatable, Sendable {
    enum Presenter: String, Equatable, Sendable { case phone, tool }

    struct Claim: Equatable, Sendable {
        var turn: Int
        var by: Presenter
        /// The requests put up (or on their way) this turn.
        var signatures: [String] = []
        /// The latest send: nil while on its way, then whether it went.
        var sent: Bool?
    }

    enum ToolStep: Equatable, Sendable {
        /// Put the frame up (the first one this turn, or a different request: it replaces the frame).
        case present
        /// The phone already put this request up and said its line: no send, no speech (the loser is silent).
        case phoneShown
        /// s1025 r2 re-check: the phone took this request, but its frame could not go up, so it said the key item aloud:
        /// no send, no speech, and nothing is on the lens.
        case phoneSaid
        /// s1025 r3 (re-check 3, nit): the phone's frame is still on its way while the lens is starting: it may go up (the
        /// phone then says its short line) or the phone says the key item aloud. No send, no speech, no lens claim.
        case phonePending
        /// The same request is already up this turn: no second send; the model still answers.
        case alreadyUp
    }

    private(set) var claim: Claim?
    /// The turn whose calendar intent was decided (once per turn).
    private(set) var decidedTurn: Int?

    init() {}

    func claimed(turn: Int) -> Claim? { claim?.turn == turn ? claim : nil }

    func decided(turn: Int) -> Bool { decidedTurn == turn }
    mutating func noteDecided(turn: Int) { decidedTurn = turn }

    /// The phone takes the turn, synchronously, before any await. False when the turn is already claimed.
    mutating func claimForPhone(turn: Int, signature: String) -> Bool {
        guard claimed(turn: turn) == nil else { return false }
        claim = Claim(turn: turn, by: .phone, signatures: [signature], sent: nil)
        return true
    }

    /// Critique B1(b): a `schedule` call streamed in this turn first: the tool path owns it.
    mutating func claimForTool(turn: Int) {
        guard claimed(turn: turn) == nil else { return }
        claim = Claim(turn: turn, by: .tool)
    }

    /// The tool path is about to put `signature` up for `turn`; `onLens`: a calendar frame is the lens's card now.
    /// Review fix: only the phone's own request (the claim's first) is "phone shown", and only while its frame is on its
    /// way, up, or could not go up (the phone then said the key item aloud). A frame that went and is gone (Done, its
    /// 60 s, another card; a typed C2 turn keeps the turn number) or a tool send that failed is put up again.
    /// s1025 r2 re-check (should-fix): a phone frame that could not go up is `phoneSaid` (nothing is on the lens).
    /// s1025 r2 re-check 2 (nit): so is one still on its way (`sent` nil) while the lens is not available
    /// (`lensAvailable`): it is about to fail, and "phone shown" told the model it was on the lens.
    /// s1025 r3 (re-check 3, nit): unless the lens is starting (`lensStarting`): the card waits for it (`readyForCard`, up
    /// to `startWaitSeconds`) and may still go up, so the answer is `phonePending`, which claims neither.
    mutating func toolStep(turn: Int, signature: String, onLens: Bool, lensAvailable: Bool = true,
                           lensStarting: Bool = false) -> ToolStep {
        guard var c = claimed(turn: turn) else {
            claim = Claim(turn: turn, by: .tool, signatures: [signature], sent: nil)
            return .present
        }
        let gone = c.sent == true && !onLens
        if c.by == .phone, c.signatures.first == signature, !gone {
            if c.sent == nil, !lensAvailable, lensStarting { return .phonePending }
            return c.sent == false || (c.sent == nil && !lensAvailable) ? .phoneSaid : .phoneShown
        }
        if c.by == .tool || c.signatures.first != signature, c.signatures.contains(signature),
           c.sent == nil || (c.sent == true && onLens) {
            return .alreadyUp
        }
        if !c.signatures.contains(signature) { c.signatures.append(signature) }
        // The phone's request put up again by the tool: the tool's from now on (its model answers it).
        if c.by == .phone, c.signatures.first == signature { c.by = .tool }
        c.sent = nil
        claim = c
        return .present
    }

    mutating func noteSent(turn: Int, _ sent: Bool) {
        guard var c = claimed(turn: turn) else { return }
        c.sent = sent
        claim = c
    }

    /// Critique B2 / B3 / m19: this turn's agenda is on its way, or went up and is still the lens's card (`onLens`):
    /// a model `show_card`, the card fallback and a quiet text reply never replace it. Review fix: once Done, its
    /// 60 s or another card took it off, nothing is held back for the rest of the turn.
    func agendaUp(turn: Int, onLens: Bool) -> Bool {
        guard let c = claimed(turn: turn), !c.signatures.isEmpty else { return false }
        switch c.sent {
        case nil: return true
        case true?: return onLens
        case false?: return false
        }
    }

    /// Critique B2: a model card of `kind` is kept off the lens while this turn's agenda is up (choices still go: the
    /// wearer was asked to pick).
    func keepsAgenda(againstCardKind kind: String, turn: Int, onLens: Bool) -> Bool {
        agendaUp(turn: turn, onLens: onLens) && kind != ShowCardKind.choices.rawValue
    }

    mutating func reset() {
        claim = nil
        decidedTurn = nil
    }
}

// MARK: - Batch (Critique M10)

enum CalendarBatch {
    /// One frame for the `schedule` calls of one response: two or three different days -> those days together; else
    /// the last call's.
    static func frameRequest(_ requests: [CalendarRequest]) -> CalendarRequest? {
        guard let last = requests.last else { return nil }
        let days: [LocalDay] = requests.compactMap { r in
            if case .day(let d) = r.kind { return d }
            return nil
        }
        let unique = Set(days)
        if days.count == requests.count, (2...3).contains(unique.count) { return CalendarRequest(.days(days)) }
        return last
    }

    /// The request a call's output may say is on the lens (the batch frame shows it).
    static func covers(_ frame: CalendarRequest, _ request: CalendarRequest) -> Bool {
        if frame == request { return true }
        if case .days(let ds) = frame.kind, case .day(let d) = request.kind { return ds.contains(d) }
        return false
    }
}

// MARK: - Tool path (the phone side of `schedule`)

/// What the `schedule` tool asks the agenda presenter (the conversation controller) to put up.
struct CalendarAgendaRequest: Sendable {
    var request: CalendarRequest
    var input: ScheduleToolInput
    var now: Date
    /// Off the record (Critique M9): the frame goes up on the phone side; nothing goes back to the model.
    var offRecord = false
    var noEndDateNotice = false
}

/// What the presenter did.
struct CalendarShown: Equatable, Sendable {
    var shown: Bool
    var by: CalendarTurnBook.Presenter
    /// The model should say its line now: false when the phone already spoke, and in quiet mode with the frame up
    /// (Critique B3: a text reply would replace the frame).
    var speak: Bool
    var quiet = false
    var access: CalendarAccess = .full
    var unverified = false
    /// s1025 r2 fix-up: the frame did not go up because the lens is off (`schedule` then says so: `lensOffNote`).
    var lensOff = false
    /// s1025 r3 (re-check 3, nit): the phone's frame is still on its way while the lens starts: it may go up or the phone
    /// may say it aloud (`schedule` then says neither: `phonePendingNote`).
    var pending = false

    /// The answer for a tool step that sent nothing (the frame is already up).
    static func skipped(_ step: CalendarTurnBook.ToolStep, quiet: Bool, access: CalendarAccess) -> CalendarShown? {
        switch step {
        case .present: return nil
        case .phoneShown: return CalendarShown(shown: true, by: .phone, speak: false, quiet: quiet, access: access)
        // s1025 r2 re-check (should-fix): the phone said it aloud; nothing is on the lens.
        case .phoneSaid: return CalendarShown(shown: false, by: .phone, speak: false, quiet: quiet, access: access)
        // s1025 r3: on its way while the lens starts: neither claimed.
        case .phonePending:
            return CalendarShown(shown: false, by: .phone, speak: false, quiet: quiet, access: access, pending: true)
        case .alreadyUp: return CalendarShown(shown: true, by: .tool, speak: !quiet, quiet: quiet, access: access)
        }
    }

    /// s1025 r2 re-check 2 (should-fix): the lens refused the frame for a reason that means nothing reached it: off,
    /// lost to heat or a phone call's screen, hidden or dismissed by the wearer (`schedule` then gets `lensOffNote`). The
    /// fix-up gave the note for `lens_off` alone, so a frame refused for heat or a call screen said "shown": false and
    /// nothing against "on the lens". An invalid frame, or a duplicate of the one already up, is not such a reason.
    static func nothingOnLens(_ reason: LensNotSentReason?) -> Bool {
        switch reason {
        case .lensOff?, .thermal?, .callScreen?, .userHidLens?, .userDismissedRestarting?: return true
        case .invalid?, .duplicate?, nil: return false
        }
    }

    /// The answer after the tool path's own send.
    static func presented(sent: Bool, quiet: Bool, access: CalendarAccess, unverified: Bool, lensOff: Bool = false) -> CalendarShown {
        CalendarShown(shown: sent, by: .tool, speak: !(quiet && sent), quiet: quiet, access: access, unverified: unverified,
                      lensOff: !sent && lensOff)
    }
}

// MARK: - Import wire

enum CalendarImportWire {
    /// `import:"on"` for the calendar alone (the live server pins `schedule` with it and memory "auto").
    static func on(flagMemoryImport: Bool, flagCalendarVoice: Bool, memoryAuto: Bool) -> Bool {
        memoryAuto && (flagMemoryImport || flagCalendarVoice)
    }
}

// MARK: - Speech and notes

enum CalendarSpeech {
    /// The create reason of the phone's own calendar line (scripted: `ScriptedResponse` "voice_cmd").
    static let lineReason = "voice_cmd:calendar"

    /// Critique m19: a response the phone created for its calendar line (no card fallback over the frame).
    static func isPhoneLine(_ reason: String) -> Bool { reason == lineReason }

    /// Critique B3 (review fix): the replies the frame already answers, whose quiet text must not replace it: the
    /// wearer's own response, a tool batch's follow-up (`tools`, `repair`) and the phone's own calendar line. A search
    /// result, a notice or another fixed line is new content and still goes up.
    static func frameAnswers(_ origin: ResponseOrigin?) -> Bool {
        switch origin {
        case nil, .wearerVoice?, .wearerText?: return true
        case .phone(let reason)?: return reason == "tools" || reason == "repair" || isPhoneLine(reason)
        }
    }

    struct Context: Equatable, Sendable {
        var quiet = false
        /// The frame went up (else the key item is said aloud).
        var lensShown = true
        /// "Private things on the lens": with the lens off, the title is not said.
        var privateToLens = true
        /// Say the calendar access line (once per conversation).
        var sayAccess = false
        var access: CalendarAccess = .full
    }

    static let undeterminedLine = "I can't see your calendar yet. Open Aster on your phone to allow it."
    static let offLine = "Calendar access is off for Aster; allow it in iPhone Settings."
    static let lockedLine = "Your calendar may be missing while the phone is locked."

    static func accessLine(_ access: CalendarAccess) -> String? {
        switch access {
        case .full: return nil
        case .undetermined: return undeterminedLine
        case .denied, .restricted, .writeOnly: return offLine
        }
    }

    /// The phone's line for its own frame (<= 12 words, never a title while the frame is up); nil = say nothing.
    /// Quiet mode says nothing while the frame is up (it is the answer). Review fix: when the frame could not go up, quiet
    /// mode still gets the key item (its text reply cannot reach the lens either, so the quiet fallback speaks it).
    static func line(_ a: LensAgenda, context c: Context) -> String? {
        if c.quiet, c.lensShown { return nil }
        let nothing = a.hero == nil && a.rows.isEmpty && a.days.allSatisfy(\.free) && a.ahead.isEmpty
        if nothing, c.access != .full { return accessLine(c.access) }
        if a.unverified, a.hero == nil { return lockedLine }
        var line: String
        if !c.lensShown {
            line = aloud(a, privateToLens: c.privateToLens)
        } else {
            line = shown(a)
        }
        if a.unverified { line += " The calendar may be missing." }
        if c.sayAccess, let access = accessLine(c.access) { line += " " + access }
        return line
    }

    /// The frame is up: one short line, time first.
    static func shown(_ a: LensAgenda) -> String {
        let h = a.hero
        switch a.layout {
        case .week:
            let opener = a.rangeWord == "next week" ? "Here's next week." : "Here's your week."
            if let h, let when = h.spokenWhen, h.kind == .next || h.kind == .now { return opener + " Next " + when + "." }
            if let e = a.emptyLine { return e + "." }
            return opener
        case .span:
            if let h, let when = h.spokenWhen { return "Here are those days. Next " + when + "." }
            return "Here are those days."
        case .free:
            switch h?.kind {
            case .busy?: return "You're busy then."
            case .free?: return "You're free then" + (h?.spokenUntil.map { ", " + $0 } ?? "") + "."
            default: return "I can't check the calendar right now."
            }
        case .next:
            guard let h, let when = h.spokenWhen else {
                return (a.emptyLine ?? (a.classesOnly ? "No classes coming up" : "Nothing coming up")) + "."
            }
            if h.kind == .now { return "Now" + (h.spokenUntil.map { " " + $0 } ?? "") + "." }
            return "Next " + when + "."
        case .day:
            guard let h else {
                var line = (a.emptyLine ?? "Nothing on") + "."
                if let first = a.ahead.first, first.lead.contains(where: \.isNumber) {
                    line += " Tomorrow starts at " + first.lead.replacingOccurrences(of: "?", with: "") + "."
                }
                return line
            }
            let day = a.rangeWord.isEmpty ? "today" : a.rangeWord
            let opener = "Here's " + day
            switch h.kind {
            case .now: return opener + ". Now" + (h.spokenUntil.map { " " + $0 } ?? "") + "."
            case .next: return opener + ". Next " + (h.spokenAt ?? h.spokenWhen ?? "") + "."
            case .first:
                let n = a.counts.items
                return opener + ": " + things(n) + ", first " + (h.spokenAt ?? h.spokenWhen ?? "") + "."
            case .allDay:
                // s1025 quality (C1): what is on, never a title: "one all-day thing". s1025 r2: an all-day hero now means
                // nothing timed that day, so the all-day items are all there is (round 1 also counted timed items that
                // were over: "three things, one all day" at 21:00).
                return opener + ": " + allDayThings(max(1, a.counts.allDay)) + "."
            default:
                return opener + ": " + things(a.counts.items) + "."
            }
        }
    }

    /// The lens could not take the frame: the key item aloud (its title only with "Private things on the lens" off).
    static func aloud(_ a: LensAgenda, privateToLens: Bool) -> String {
        guard let h = a.hero else { return (a.emptyLine ?? "Nothing on") + "." }
        let title = privateToLens ? nil : h.title
        switch h.kind {
        case .free: return "You're free then" + (h.spokenUntil.map { ", " + $0 } ?? "") + "."
        case .busy: return "You're busy then" + (title.map { ": " + $0 } ?? "") + "."
        case .unknown: return "I can't check the calendar right now."
        case .now: return "Now" + (h.spokenUntil.map { " " + $0 } ?? "") + (title.map { ", " + $0 } ?? "") + "."
        case .allDay:
            // s1025 quality (C1): an all-day hero has no time; before, this fell to "Next " + nothing ("Next .").
            let day = a.rangeWord.isEmpty ? "today" : a.rangeWord
            if let title { return "All day " + day + ": " + title + "." }
            let said = allDayThings(max(1, a.counts.allDay))
            return said.prefix(1).uppercased() + said.dropFirst() + " " + day + "."
        default:
            let word = h.kind == .first ? "First" : "Next"
            return word + " " + (h.spokenWhen ?? "") + (title.map { ", " + $0 } ?? "") + "."
        }
    }

    /// "one thing", "three things", "12 things".
    static func things(_ n: Int) -> String {
        number(n) + (n == 1 ? " thing" : " things")
    }

    /// "no", "one" … "nine", then digits.
    static func number(_ n: Int) -> String {
        let words = ["no", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
        return n >= 0 && n < words.count ? words[n] : String(n)
    }

    /// s1025 quality (C1): "one all-day thing", "two all-day things".
    static func allDayThings(_ n: Int) -> String {
        number(n) + (n == 1 ? " all-day thing" : " all-day things")
    }

    // MARK: Tool notes

    static let shownNote = "The agenda is on the lens. Say one short line, time first; don't read the list or titles "
        + "unless asked. Do not call show_card for it."
    static let quietNote = "The agenda is on the lens. Reply with at most 4 words. Do not call show_card for it."
    static let phoneShownNote = "The phone already put this on the lens and said it. Say nothing more."
    /// s1025 r2 re-check (should-fix): the phone took the turn but its frame could not go up (the lens is off), so it said
    /// the key item aloud. A `schedule` call of the same turn answered "shown": true with `phoneShownNote`, against
    /// 18cecb2's "never on the lens". The tool still stays silent (no second reply over the phone's line), so this note
    /// does not ask for one (`lensOffNote` says to say what is on).
    static let phoneSaidNote = "Nothing was shown on the lens; the phone already said it aloud. Say nothing more; never say "
        + "it is on the lens."
    /// s1025 r3 (re-check 3, nit): the phone's frame is still on its way while the lens starts (`CalendarShown.pending`).
    /// f452f5d answered `phoneSaidNote` then, but if the display comes up the frame goes up and the phone says its short
    /// line, and a model told "never say it is on the lens" may deny it. This note claims neither.
    static let phonePendingNote = "The phone is showing or saying this. Say nothing more."
    static let offRecordNote = "Off the record: say one short line, no details."
    static let offRecordNotShownNote = "Off the record: say you can't show it right now, in a few words."
    static let unverifiedNote = "The phone is locked and the calendar came back empty: never say they are free; say the "
        + "calendar may be missing until the phone is unlocked."
    static let beyondWindowNote = "Say you can only see a few weeks ahead, in a few words."
    /// The `schedule` answer when the phone has no calendar input (ToolRouter without the vault, MemoryConversation).
    static let unavailableNote = "Say you can't see the schedule right now, in a few words."
    /// s1025 r2 fix-up (skeptic should-fix): the `schedule` answer when the lens is off and nothing was shown. After the
    /// 25 Oct lens drop the model said the calendar was "back up on your lens": the server's tool text says the phone
    /// puts the agenda on the lens, and a not-shown output said nothing against it. Measured in text (convbench, fresh
    /// wording, card tools removed or still declared): trials claiming it is on the lens 0/12 with this note, 4/12
    /// without (the skeptic's run: 0/8 with it).
    static let lensOffNote = "The lens is off: nothing was shown. Say what is on in a few words; never say it is on the lens."
    /// Critique B2: the note of a model card that would have replaced this turn's agenda.
    static let keptNote = "The agenda is already on the lens. Do not call show_card for it; just answer."

    /// s1025 quality (C1): injected once the phone has shown the calendar for a wearer's ask (voice path). Title-free
    /// (the summary: range, counts, the hero's time; Critique M7, M8). 25 Oct: the model saw only the phone's short
    /// lines in the conversation ("Nothing else today.") and, asked to say another phone line once the lens dropped,
    /// answered the calendar ask itself with "I can't pull up your calendar". The "Lens shows" line goes with the lens;
    /// this stays in the conversation. s1025 r2 (review should-fix): so it never says "on the lens" (round 1's bench:
    /// "It's already up on the lens" in 8/16 just as the lens dropped); it says when the phone showed it (`at`,
    /// "11:58"), and the context block's "Lens shows" line says whether it is still up.
    static func phoneShowedNote(summary: String, lensShown: Bool, schedulePinned: Bool, at: String) -> String {
        "[Note from the Aster phone app: at " + at + " the phone showed the wearer's calendar (" + summary + ") "
            + (lensShown ? "and said a short line about it" : "and said it aloud")
            + ". You can see and show their calendar: never say you can't see it, pull it up or show it."
            + (schedulePinned ? " For more about it, call schedule." : "") + "]"
    }

    /// The note for a `schedule` output whose frame the presenter handled.
    static func toolNote(_ s: CalendarShown) -> String? {
        if s.by == .phone, !s.speak { return s.pending ? phonePendingNote : s.shown ? phoneShownNote : phoneSaidNote }
        guard s.shown else { return nil }
        if s.unverified { return unverifiedNote }
        return s.quiet ? quietNote : shownNote
    }
}

// MARK: - s1025 quality (C1): a calendar denial after the phone showed the calendar

/// 25 Oct: 12 s after the phone's calendar line, the lens line said with the whole conversation in view came out as a
/// denial that the calendar could be pulled up, and played for 8 s. r2 sends exact phone lines without the
/// conversation and cuts a tagged line that runs off script, but an untagged reply (the server may not echo the tag)
/// or the model's own reply to a later turn is only logged. A reply that denies the calendar shortly after the phone
/// showed it with full access is false whoever created it: the controller cuts it before more words.
///
/// s1025 r2 (review must-fix: round 1 cut true replies such as "I can't see that far ahead in your calendar"): only a
/// denial of ACCESS counts. An access verb, then optional "your" / "the", then calendar or diary, with nothing else
/// between ("I can't pull up your calendar", "I cannot access the diary"); "pull / bring your calendar up"; "I don't
/// have access to your calendar". "Show" and "display" are not access verbs (with the lens off "I can't show your
/// calendar right now" is true). A clause with a limit word (any, anything, that far, ahead, work, other, beyond, until,
/// …) is a true limit, not a denial, and a clause is judged only once it has ended (the reply streams: the limit word
/// may come later in it). "I can't pull it up" counts only on a turn that asked about the calendar. A turn whose
/// `schedule` answer said a true limit (off the record and not shown, beyond the read window, a locked phone, no
/// calendar, access not allowed) is never cut (`honestLimit`, the controller's `calendarLimitTurn`).
///
/// s1025 r2 fix-up (skeptic must-fix and should-fix): round 2 still cut true replies at their first clause mark ("I
/// can't pull up your calendar on the lens right now, but …" with the lens off, "I can't see your calendar, your
/// phone's locked.", "I couldn't find the calendar entry for …") and missed common denials ("I can't actually see your
/// calendar", "I don't have direct access to your Google Calendar"). Now:
/// - the calendar must END its clause, apart from a few words such as "right now", "from here", "directly" (so "the
///   calendar entry", "the calendar on your Mac", "your calendar on the lens" are never a denial of access);
/// - a sentence that names the lens, the glasses, a display or screen, or says aloud / out loud, or holds a limit word
///   anywhere (not only before the first comma), is never cut; so a denial is judged once its sentence has ended (or,
///   with `final`, at the transcript's done event for its last clause);
/// - up to two words such as "actually", "directly", "seem to" may stand before the verb, "direct" before "access",
///   "what's in" before the calendar, a product name the phone's own calendar goes by before it ("Google", "iPhone"),
///   and "I don't have your calendar" counts.
/// The 25 Oct denial ("I can't pull up your calendar directly right now. You can …") is still cut at its first sentence
/// with the lens on (s1025 r2 re-check 2: see the lens-off case below).
///
/// s1025 r2 re-check (should-fix): with the lens off, a true reply may name the lens or a limit only in its next sentence
/// ("I can't pull up your calendar right now. The lens is off, but you're free all afternoon.", "I can't see your
/// calendar right now. Your phone is locked."), and the fix-up cut it at its first sentence (9 of 51 fresh true sentences
/// had this shape). While the lens is unavailable (`lensOff`) a denial sentence is judged only once the sentence after
/// it has ended, or at the transcript's done event, and a reply in which any sentence names the lens, the glasses, a
/// display or screen, or a limit is never cut. A `schedule` answer with the lens off (`CalendarSpeech.lensOffNote`) is a
/// limit turn too.
/// s1025 r2 re-check 2 (nit): this changes the real 25 Oct case, which the fix-up did not say. The lens went lost
/// (lens_off) at 11:58:34.557 and the denial's response was created at 11:58:35.0, so the lens was off: that denial is
/// now cut once its next sentence has ended (there at its end, 171 of 171 characters), not at its first (49). On that
/// day its whole transcript arrived before its audio began, so it would still have been silent; in ordinary timing about
/// its first sentence plays before the cut. The trade: a true lens-off reply that names the lens or a limit in its next
/// sentence is never cut. Still cut after its second sentence: a true lens-off reply that gives the answer without
/// naming the lens or a limit.
///
/// s1025 r2 re-check (nit): wordings it still missed (9 of 31 fresh shapes): an adverb between "don't" / "do not" and
/// "have" ("I don't currently have access to your calendar") or between "not" and "able to" ("I'm not actually able to
/// see your calendar"), "I do not have direct calendar access", "I don't have any access to your calendar" ("any" is
/// otherwise a limit word), and on a calendar turn "I can't access / see / open / check it" when it is the reply's first
/// sentence (later in a reply, "it" is often an event's link or invite).
enum CalendarDenial {
    /// How long after the phone showed the calendar a denial is cut [M].
    static let window: Double = 600

    private static let cannot = "(?:can'?t|cannot|can not|unable to|not\\s+(?:(?:actually|currently|really)\\s+)?able\\s+to|"
        + "couldn'?t|could not)"
    /// "I don't currently have", "I do not actually have" (s1025 r2 re-check).
    private static let haveNot = "(?:don'?t|do not|doesn'?t|does not)\\s+(?:(?:currently|actually|really|even)\\s+)?have"
    /// Up to two words between the cannot-phrase and the verb ("I can't actually see", "I can't seem to pull up").
    private static let adverbs = "(?:(?:actually|directly|currently|really|just|quite|seem to)\\s+){0,2}"
    /// Verbs of access (never "show" / "display": a lens that is off makes those true).
    private static let verb = "(?:pull up|bring up|access|see|open|check|read|view|look at|look into|get to|get into|reach|"
        + "connect to|load|find)"
    /// "I can't see what's in your calendar".
    private static let what = "(?:(?:what'?s|what is)\\s+(?:in|on)\\s+)?"
    private static let owner = "(?:(?:your|the|a)\\s+)?"
    /// A name the phone's own calendar goes by ("your Google Calendar"); never another device's or account's.
    private static let product = "(?:(?:google|apple|icloud|iphone|phone'?s|phone)\\s+)?"
    /// The calendar, or a view of it ("I can't pull up a calendar view from here"). Never its app: Aster truly can't
    /// open the phone's apps.
    private static let noun = "(?:calendar|diary)(?:\\s+view)?"
    /// What may follow the calendar before its clause ends ("… your calendar right now", "… from here, sorry").
    private static let tail = "(?:\\s+(?:right now|at the moment|at all|from here|directly|currently|for you|now|here|today))*"
        + "\\s*$"

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    /// The access denials, each with the calendar ending its clause.
    private static let access: [NSRegularExpression] = [
        "\\b\(cannot)\\s+\(adverbs)\(verb)\\s+\(what)\(owner)\(product)\(noun)\(tail)",
        "\\b\(cannot)\\s+\(adverbs)(?:pull|bring)\\s+\(owner)\(product)\(noun)\\s+up\(tail)",
        "\\b\(haveNot)\\s+(?:(?:any\\s+)?(?:direct\\s+)?access\\s+to\\s+)?\(owner)\(product)\(noun)\(tail)",
        "\\bno\\s+(?:direct\\s+)?access\\s+to\\s+\(owner)\(product)\(noun)\(tail)",
        // s1025 r2 re-check: "I do not have direct calendar access".
        "\\b\(haveNot)\\s+(?:any\\s+)?(?:direct\\s+)?\(product)(?:calendar|diary)\\s+access\(tail)",
    ].compactMap(regex)

    /// "I can't pull it up": the calendar only on a turn that asked about it.
    private static let pronoun: [NSRegularExpression] = [
        "\\b\(cannot)\\s+\(adverbs)(?:pull|bring)\\s+(?:it|that)\\s+up\(tail)",
    ].compactMap(regex)

    /// s1025 r2 re-check: "I can't access it", "I can't check that for you": on a calendar turn, and only as the reply's
    /// first sentence (later in a reply, "it" is often an event's link or invite).
    private static let openingPronoun: [NSRegularExpression] = [
        "\\b\(cannot)\\s+\(adverbs)(?:access|see|open|check)\\s+(?:it|that)\(tail)",
    ].compactMap(regex)

    /// "any access" is not a limit ("I don't have any access to your calendar"); "any" elsewhere is ("any meetings").
    private static let anyAccess: NSRegularExpression? = regex("\\bany\\s+access\\b")

    /// A sentence with one of these says a true limit ("that far ahead", "your work calendar", "your phone's locked",
    /// "only the one on this phone") or is about the lens, not access ("on the lens", "out loud").
    private static let limitWords: NSRegularExpression? = regex(
        "\\b(?:any|anything|that far|ahead|work|other|beyond|further|past|until|unless|unlock|unlocked|locked|only|yet|"
            + "permission|allowed|allow|settings|lens|glasses|display|screen|aloud|out loud|mac|outlook|laptop|computer|"
            + "ipad|account|record|private|shared)\\b")

    /// Words that join two clauses: the calendar may end its clause right before one.
    private static let joiners: NSRegularExpression? = regex(
        "\\s+(?:but|so|and|or|because|since|as|though|although|if|unless|until|while|when|which)\\s+")

    /// The sentences of `text` that have ended (". ? ! …" or a line break follows them), and with `final` (the
    /// transcript's done event) the last one too: the reply streams, and a limit later in a sentence still counts.
    static func endedSentences(_ text: String, final: Bool = false) -> [String] {
        var out: [String] = []
        var current = ""
        for ch in text {
            if ".?!\u{2026}\n".contains(ch) {
                if !current.trimmingCharacters(in: .whitespaces).isEmpty { out.append(current) }
                current = ""
            } else {
                current.append(ch)
            }
        }
        if final, !current.trimmingCharacters(in: .whitespaces).isEmpty { out.append(current) }
        return out
    }

    /// A sentence's clauses: split at ", ; : — –" and before a joining word ("but", "because", …).
    static func clauses(_ sentence: String) -> [String] {
        var marked = sentence
        if let joiners {
            marked = joiners.stringByReplacingMatches(in: sentence, range: NSRange(sentence.startIndex..., in: sentence),
                                                      withTemplate: ",")
        }
        return marked.split(whereSeparator: { ",;:\u{2014}\u{2013}".contains($0) }).map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// The words deny access to the calendar ("I can't pull up your calendar.", "I don't have access to your diary."),
    /// judged per ended sentence (`final`: the last one too); `calendarTurn`: this turn asked about the calendar, so "I
    /// can't pull it up." counts. Curly apostrophes fold. `lensOff` (s1025 r2 re-check): the lens is unavailable, so a
    /// denial sentence counts only once the sentence after it has ended (or with `final`), and never when any sentence
    /// so far names the lens or a limit.
    static func isDenial(_ spoken: String, calendarTurn: Bool = false, final: Bool = false, lensOff: Bool = false) -> Bool {
        let t = spoken.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
        let patterns = calendarTurn ? access + pronoun : access
        let sentences = endedSentences(t, final: final)
        func limited(_ sentence: String) -> Bool {
            let s = anyAccess?.stringByReplacingMatches(in: sentence, range: NSRange(sentence.startIndex..., in: sentence),
                                                        withTemplate: "access") ?? sentence
            return limitWords?.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
        }
        if lensOff, sentences.contains(where: limited) { return false }
        for (index, sentence) in sentences.enumerated() {
            if limited(sentence) { continue }
            // The lens is off: the next sentence may still say so.
            if lensOff, !final, index == sentences.count - 1 { continue }
            let checked = calendarTurn && index == 0 ? patterns + openingPronoun : patterns
            for clause in clauses(sentence) {
                let range = NSRange(clause.startIndex..., in: clause)
                if checked.contains(where: { $0.firstMatch(in: clause, range: range) != nil }) { return true }
            }
        }
        return false
    }

    /// Cut it: the phone showed the calendar (full access, readable) within `window`, the reply is not the phone's own
    /// calendar line (its access lines are true), and this turn's `schedule` answer did not say a true limit
    /// (`limitNoted`). `final`: the transcript is done, so its last clause is judged too.
    static func cuts(spoken: String, shownAt: Double?, now: Double, phoneCalendarLine: Bool, limitNoted: Bool = false,
                     calendarTurn: Bool = false, final: Bool = false, lensOff: Bool = false) -> Bool {
        guard !phoneCalendarLine, !limitNoted, let shownAt, now >= shownAt, now - shownAt <= window else { return false }
        return isDenial(spoken, calendarTurn: calendarTurn, final: final, lensOff: lensOff)
    }

    /// The notes of a `schedule` answer that tell the model to say a true limit (s1025 r2 re-check: the lens is off and
    /// nothing was shown, too).
    static let limitNotes = [CalendarSpeech.offRecordNotShownNote, CalendarSpeech.beyondWindowNote,
                             CalendarSpeech.unverifiedNote, CalendarSpeech.unavailableNote, CalendarSpeech.lensOffNote]

    /// A `schedule` answer that says a true limit: an error (beyond the read window, unavailable, off the record), a
    /// limit note, the calendar unverified (a locked phone), or an access line (access not allowed). A reply to it may
    /// truly say the calendar can't be seen or shown.
    static func honestLimit(_ output: JSONValue) -> Bool {
        if output["error"] != nil || output["access_line"] != nil { return true }
        if output["calendar"]?.stringValue == "unverified" { return true }
        if output["off_record"]?.boolValue == true, output["shown"]?.boolValue != true { return true }
        guard let note = output["note"]?.stringValue else { return false }
        return limitNotes.contains { note.contains($0) }
    }
}
