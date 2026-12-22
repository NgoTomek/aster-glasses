// Wave 2 leave-now L8 (docs/wave2/leave-now-design.md §4.2, §4.3, critique A5, B11, B12, G; plan issues 15, 16): the voice
// side, pure.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// - `LeaveVoice.intent`: "When should I leave?" and its family (design §4.2), matched against the whole utterance with
//   CalendarVoice.match (anchored, critique G) after CalendarVoice.core's clean-up: lower case, contractions, and its leading
//   "can I" / "so" / "Aster" strip, which turns "can I make it" into "make it" (plan issue 16). Never past 120 characters,
//   never when a voice command claims the utterance (the calendar's rule, +Calendar.swift), never for another destination
//   ("for the airport") or another starting point ("from Waterloo", critique B12), and never with no trip ahead. These
//   phrases are never a calendar, weather or time ask, and theirs are never these: L9 asks the calendar first, then leave,
//   then the phone intent cards.
// - The search shortcut (design §4.3, critique B12): `travelQuery` (the model's quick_search is a travel question),
//   `namesPlan` (it names the planned trip: token Jaccard 0.5 or more with the place or the title, or "my next"),
//   `namesAnotherOrigin`, `planFresh`, and the gate `shortcut`, whose codes go in `leave_search_shortcut.why`.
//   `searchOutput` is the phone's answer: the clock time first ("Leave by 09:41 for the 10:00: 14 min walk (Apple Maps
//   09:35)."), the relative minutes worked out by the phone at call time (the model's "Now:" can be 10 min old, plan issue
//   15), never the origin, the title or the place (critique A5), and "The leave card is on the lens." only when it went up.
// - `LeaveAskedCard` (critique B11): the card he asks for shows the plan the model was given (the latched line's) at once.
//   A plan more than 3 min old is refreshed for the ask, bounded at 3.5 s; a refresh in that time that moves a time the
//   card states by 2 min or more (the latch's own rule) updates it in place, once.
// - L9, what the conversation keeps and builds (ConversationController+Leave.swift): `LeaveTurnBook` (the turn's leave
//   question and the one card he asked for, claimed before any await, updated in place at most once and never brought
//   back once it left the lens), `LeaveAskedCard.lensCard` (in the clock the line was latched in, so the card reads the
//   times the model says) and `LeaveVoice.modelCardKindsKept`.
//
// Nothing here logs (the caller logs codes only). Nothing here is hardware-verified.

import Foundation

/// A leave question in his own words (design §4.2); the form is the `leave_intent` log code.
struct LeaveIntent: Equatable, Sendable {
    enum Form: String, Equatable, Sendable {
        /// "When should I leave?", "Is it time to go?", "Should I leave now?", "Do I need to leave soon?"
        case when
        /// "How long to get there?", "How long to my lecture?"
        case howLong = "how_long"
        /// "How far is my next class?"
        case howFar = "how_far"
        /// "Will I make it?", "Can I make it?"
        case makeIt = "make_it"
        /// "Am I going to be late?"
        case late
    }

    var form: Form
}

/// Whether the phone answers the model's quick_search (design §4.3), and why not (`leave_search_shortcut.why`).
enum LeaveShortcut: Equatable, Sendable {
    case answer
    /// The search runs as today: flag_off, not_travel, other_origin, no_plan, stale, not_named.
    case search(String)

    var why: String {
        switch self {
        case .answer: return "answered"
        case .search(let why): return why
        }
    }
}

enum LeaveVoice {
    /// Longer utterances are about something else (the calendar's limit).
    static let maxCharacters = CalendarVoice.maxCharacters
    /// The note a model `show_card` gets while the phone's leave card is up for the turn (L9's kept rule).
    static let keptNote = "The phone already put the leave card on the lens. Do not call show_card for it; just answer."

    // MARK: Intents (design §4.2)

    /// Leaving, on CalendarVoice.core's text. "leave" may take the place he leaves ("leave home", "leave work").
    private static let verb = "(?:leave(?: home| the house| here| the flat| work| the office)?|go|set off|head out|head off|get going"
        + "|get moving|make a move|be off)"
    private static let who = "(?:i|we)"
    private static let soon = "(?: now| yet| soon| today| this morning| this afternoon| this evening)?"
    private static let onTime = "(?: on time| in time)?"
    /// The destination, captured for the guard.
    private static let destination = "(?: (?:for|to|to get to|to be at|to make it to|to make it for) (.+))?"

    /// The phrase families, matched whole; the last group that took part is the destination.
    private static let patterns: [(LeaveIntent.Form, String)] = [
        (.when, "(?:when|what time) (?:should|do|shall|must|would|will|can) \(who) (?:need to |have to |want to |ideally )?"
            + verb + soon + destination),
        (.when, "(?:when|what time) (?:have i got|have we got|do i have|do we have) to " + verb + soon + destination),
        (.when, "(?:when's|what's) the (?:latest|best time|earliest) (?:i can|i should|i need to|we can|we should|to|for me to) "
            + verb + destination),
        (.when, "how soon (?:should|do|must) \(who) (?:need to |have to )?" + verb + destination),
        (.when, "(?:how long|how much time) (?:do i have |have i got |is there )?(?:until|till|before) \(who) "
            + "(?:need to |have to |should |must |can )?" + verb + destination),
        (.when, "is it time (?:for me |for us )?to " + verb + soon + destination),
        (.when, "should \(who) " + verb + soon + destination),
        (.when, "do \(who) (?:need|have|got) to " + verb + soon + destination),
        (.howLong, "how long (?:will|does|would) it take(?: me| us)? to (?:get|walk|go)(?: to)? (there|.+)"),
        (.howLong, "how long (?:is it|will it be|would it be) to (?:get to |walk to |go to )?(there|.+)"),
        (.howLong, "how long to (?:get|walk|go)(?: to)? (there|.+)"),
        (.howLong, "how long to ((?:my|the) .+)"),
        (.howLong, "how long(?: is|'s) (?:the|my) (?:walk|journey|trip|commute|ride)(?: (?:to|there)(?: (.+))?)?"),
        (.howFar, "how far(?: away)? (?:is|'s)(?: it to)? ((?:my|the) .+)"),
        (.makeIt, "(?:(?:will|can|could|would|shall) \(who) |(?:am i|are we) (?:going to|gonna) "
            + "|do you think (?:i'll|i will|we'll|we will) )?make it" + onTime + "(?: (?:to|for) (.+?))?" + onTime),
        (.late, "(?:am i|are we|will i be|will we be|am i going to be|am i gonna be|are we going to be) (?:running )?late"
            + "(?: (?:for|to) (.+))?"),
    ]

    /// Words a destination may use for the next trip without naming it (design §4.2).
    static let genericDestinations: Set<String> = ["next", "lecture", "class", "meeting", "appointment", "it", "there"]

    /// The leave question in `transcript` about `trip` (its place, as found, helps the destination guard), or nil (the
    /// model answers it). `picture`: the lens's picture context, so a picture command wins as it does for the calendar.
    static func intent(_ transcript: String, trip: LeaveTrip?, place: LeavePlace? = nil,
                       picture: PictureCommandContext = .none) -> LeaveIntent? {
        guard let trip, transcript.count <= maxCharacters else { return nil }
        let t = CalendarVoice.core(transcript)
        guard !t.isEmpty, VoiceCommandParser.parse(transcript, picture: picture) == nil, !namesAnotherOrigin(t) else { return nil }
        for (form, pattern) in patterns {
            guard let m = CalendarVoice.match(pattern, t) else { continue }
            if let words = m.dropFirst().compactMap({ $0 }).last, !destinationIsTheTrip(words, trip: trip, place: place) { continue }
            return LeaveIntent(form: form)
        }
        return nil
    }

    /// "for / to <words>": the trip's title or place, or a generic word for the next trip ("my lecture", "it", "there").
    private static func destinationIsTheTrip(_ words: String, trip: LeaveTrip, place: LeavePlace?) -> Bool {
        let asked = tokens(words, dropping: destinationStopWords)
        guard !asked.isEmpty else { return false }
        var known = tokens(trip.title, dropping: destinationStopWords)
        for text in [place?.name, trip.placeTitle, trip.placeText].compactMap({ $0 }) {
            known.formUnion(tokens(text, dropping: destinationStopWords.union(LeaveTrips.placeStopWords)))
        }
        known.formUnion(genericDestinations.map(ScheduleText.rstripS))
        return !asked.isDisjoint(with: known)
    }

    private static let destinationStopWords: Set<String> = ["the", "my", "a", "an", "our", "your", "this", "that", "to", "for", "at",
                                                            "of", "on", "in", "s"]

    // MARK: Origins (critique B12)

    /// Where he is, said another way: the plan's own starting point.
    static let hereOrigins: Set<String> = ["here", "where i am", "where i'm", "me", "my location", "current location",
                                           "my current location", "my position", "current position", "this location", "now",
                                           "right now"]
    private static let originEnds: Set<String> = ["to", "for", "until", "till", "by", "at", "and", "then", "on", "in"]

    /// The words name a starting point other than where he is ("from Waterloo", "from the office"); "from here", "from my
    /// location" and "from now" do not.
    static func namesAnotherOrigin(_ text: String) -> Bool {
        let words = normalise(text).split(separator: " ").map(String.init)
        for (i, w) in words.enumerated() where w == "from" {
            var origin: [String] = []
            for x in words[(i + 1)...] {
                if originEnds.contains(x) { break }
                origin.append(x)
            }
            guard !origin.isEmpty else { continue }
            let said = origin.joined(separator: " ")
            if hereOrigins.contains(said) { continue }
            if origin.allSatisfy({ $0.first?.isNumber == true || $0 == "am" || $0 == "pm" }) { continue }   // "from 9:30"
            return true
        }
        return false
    }

    // MARK: The search shortcut (design §4.3)

    static let travelWords: Set<String> = ["leave", "leaving", "travel", "travelling", "traveling", "walk", "walking", "walks",
                                           "journey", "journeys", "tube", "underground", "bus", "buses", "train", "trains", "late",
                                           "commute", "commuting", "transit", "route", "routes", "directions", "eta"]
    static let travelPhrases = ["get to", "getting to", "how long", "make it", "set off", "head out"]

    /// The model's quick_search query is a travel question (design §4.3's words).
    static func travelQuery(_ query: String) -> Bool {
        let n = " " + normalise(query) + " "
        if travelPhrases.contains(where: { n.contains(" " + $0 + " ") }) { return true }
        return n.split(separator: " ").contains { travelWords.contains(String($0)) }
    }

    /// Search words that say nothing about where.
    private static let queryNoise: Set<String> = travelWords.union([
        "how", "long", "what", "whats", "when", "time", "times", "take", "takes", "taking", "get", "getting", "go", "going",
        "from", "to", "for", "by", "my", "me", "i", "is", "it", "will", "can", "should", "do", "does", "need", "much", "far",
        "minutes", "minute", "mins", "min", "there", "here", "current", "location", "now", "today", "best", "way", "fastest",
        "quickest", "public", "transport", "distance", "near", "nearby", "the", "a", "an", "of", "and", "at", "in", "on", "s",
    ])

    /// The query names the planned trip: token Jaccard 0.5 or more with its place or its title, or "my next".
    static func namesPlan(_ query: String, trip: LeaveTrip, place: LeavePlace?) -> Bool {
        if (" " + normalise(query) + " ").contains(" my next ") { return true }
        let asked = tokens(query, dropping: queryNoise.union(LeaveTrips.placeStopWords))
        guard !asked.isEmpty else { return false }
        let targets = [trip.title, place?.name, trip.placeTitle, trip.placeText].compactMap { $0 }
        return targets.contains { target in
            let known = tokens(target, dropping: LeaveTrips.placeStopWords)
            guard !known.isEmpty else { return false }
            return Double(asked.intersection(known).count) / Double(asked.union(known).count) >= LeaveTiming.placeTokenOverlap
        }
    }

    /// Design §4.3: evaluated in the last 3 min, with the latest fix and the route inside the planner's maximum ages (3 min
    /// and 150 m for the fix, 10 min for a walk, 3 min for transit inside the active window; 15 min, 300 m and 15 min
    /// outside it).
    static func planFresh(_ plan: LeavePlan, evaluatedAt: Date, fix: LeaveFix?, now: Date) -> Bool {
        guard now.timeIntervalSince(evaluatedAt) <= LeaveTiming.voicePlanFresh else { return false }
        let inWindow = LeavePlanner.inWindow(plan, now: now)
        guard !LeavePlanner.needsFix(fix, now: now, inWindow: inWindow, moving: false) else { return false }
        let maxAge: Double
        switch plan.route.kind {
        case .walk: maxAge = inWindow ? LeaveTiming.walkRouteAgeActive : LeaveTiming.walkRouteAgeIdle
        case .transit: maxAge = inWindow ? LeaveTiming.transitRouteAgeActive : LeaveTiming.transitRouteAgeIdle
        }
        return now.timeIntervalSince(plan.route.checkedAt) <= maxAge
    }

    /// The phone answers the quick_search when: the shortcut is on (flagLeaveSearchShortcut, leave-now active), the query
    /// is a travel question from where he is, the plan is fresh, and either this turn asked a leave question or the query
    /// names the trip.
    static func shortcut(query: String, plan: LeavePlan?, evaluatedAt: Date?, fix: LeaveFix?, now: Date, turnMatched: Bool,
                         enabled: Bool) -> LeaveShortcut {
        guard enabled else { return .search("flag_off") }
        guard travelQuery(query) else { return .search("not_travel") }
        guard !namesAnotherOrigin(query) else { return .search("other_origin") }
        guard let plan, let evaluatedAt else { return .search("no_plan") }
        guard planFresh(plan, evaluatedAt: evaluatedAt, fix: fix, now: now) else { return .search("stale") }
        guard turnMatched || namesPlan(query, trip: plan.trip, place: plan.place) else { return .search("not_named") }
        return .answer
    }

    /// The quick_search output the phone gives instead of a search: status "answered", source "phone_maps", the answer as a
    /// clock time, the relative minutes from the phone's own clock while there is a leave time ahead ("in 6 min", "now"),
    /// and the note. No origin, no title, no place.
    static func searchOutput(_ plan: LeavePlan, now: Date, zone: TimeZone, uses24h: Bool, cardSent: Bool) -> JSONValue {
        func clock(_ date: Date) -> String { LeaveNotices.clock(date, zone: zone, uses24h: uses24h) }
        let event = "the " + LeaveNotices.eventTime(plan.trip, zone: zone, uses24h: uses24h)
        // The line's own words for the status and the source (oldest check, critique C3).
        let status = LeaveContext.status(plan)
        let source = LeaveContext.source(plan, zone: zone, uses24h: uses24h)
        var relative: String?
        let answer: String
        switch plan.stage {
        case .later, .soon, .headsUp, .now:
            let minutes = Int((plan.leaveAt.timeIntervalSince(now) / 60).rounded(.up))
            relative = minutes >= 1 ? "in \(minutes) min" : "now"
            var travel = LeaveNotices.travelPhrase(plan.route) + (status.map { ", " + $0 } ?? "")
            if plan.lateMinutes > 0 { travel += ", arrive about " + clock(plan.etaArrive) }
            answer = (plan.backToBack ? "Leave at " : "Leave by ") + clock(plan.leaveAt) + " for " + event + ": " + travel
                + " (" + source + ")."
        case .late, .gone:
            let late = plan.lateMinutes > 0 ? ", \(plan.lateMinutes) min late" : ""
            answer = "Leave now: arrive about " + clock(plan.etaArrive) + " for " + event + late
                + " (" + ([status, source].compactMap { $0 }.joined(separator: "; ")) + ")."
        case .underway:
            answer = "On the way: arrive about " + clock(plan.etaArrive) + " for " + event
                + " (" + ([status, source].compactMap { $0 }.joined(separator: "; ")) + ")."
        case .there:
            answer = "Already there for " + event + "."
        }
        let note = "From the phone's maps." + (cardSent ? " The leave card is on the lens." : "")
            + " Say the time first in one short sentence; do not search again."
        var out: [String: JSONValue] = ["status": "answered", "source": "phone_maps", "answer": .string(answer), "note": .string(note)]
        if let relative { out["relative"] = .string(relative) }
        return .object(out)
    }

    // MARK: The card he asks for (critique B11)

    /// A plan more than 3 min old is refreshed for an ask (bounded at 3.5 s; `LeaveAskedCard.refreshed`).
    static func refreshNeeded(evaluatedAt: Date?, now: Date) -> Bool {
        guard let evaluatedAt else { return true }
        return now.timeIntervalSince(evaluatedAt) > LeaveTiming.voicePlanFresh
    }

    // MARK: Text

    /// Lower case, curly apostrophes straightened, punctuation to spaces, single spaces.
    static func normalise(_ text: String) -> String {
        PhoneIntentCards.normalise(text)
    }

    /// Lowercased letter-and-digit words with accents folded and trailing "s" stripped the resolver's way, less `dropping`.
    static func tokens(_ text: String, dropping: Set<String>) -> Set<String> {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_GB"))
        var words: [String] = []
        var current = ""
        for ch in folded {
            if ch.isLetter || ch.isNumber {
                current.append(ch)
            } else if !current.isEmpty {
                words.append(current)
                current = ""
            }
        }
        if !current.isEmpty { words.append(current) }
        return Set(words.filter { !dropping.contains($0) }.map(ScheduleText.rstripS).filter { !$0.isEmpty })
    }
}

/// Critique B11: the card he asked for. It shows the plan the model was given (the latched line's) at once; a refresh that
/// lands within 3.5 s and moves the time it states by 2 min or more (or brings a plan where there was none) updates it in
/// place, once. LeaveNowController (L10) hands it out; the conversation (L9) draws it (`lensCard`) and sends it.
struct LeaveAskedCard: Equatable, Sendable {
    let trip: LeaveTrip
    /// What the card shows: the latched plan, or why there is none.
    private(set) var plan: LeavePlan?
    private(set) var unavailable: LeaveUnavailable?
    let askedAt: Date
    /// L9: the clock the line was latched in (its zone and 12 / 24 h rule), so the card reads the times the model says.
    let zone: TimeZone
    let uses24h: Bool
    /// The one in-place update has been used.
    private(set) var updated = false

    /// The card for an ask at `now`, from the latched line. nil with nothing latched (no trip ahead).
    init?(latched: LeaveContextLatch.Snapshot?, at now: Date) {
        guard let latched else { return nil }
        trip = latched.trip
        plan = latched.plan
        unavailable = latched.unavailable
        askedAt = now
        zone = latched.zone
        uses24h = latched.uses24h
    }

    /// The refresh's plan, landing at `now`. True when the card is updated in place: the first update, within the 3.5 s
    /// bound, the same trip, and a time it states moved 2 min or more (the latch's rule, `LeaveContext.statedTimeMoved`, so
    /// the card and the line stay in step; or the stage now reads differently, or there was no plan). A refresh never turns
    /// the card into "no travel time".
    @discardableResult
    mutating func refreshed(_ new: LeavePlan?, at now: Date) -> Bool {
        guard !updated, let new, new.trip.key == trip.key, LeaveContext.shape(plan: new, unavailable: nil) != nil,
              now.timeIntervalSince(askedAt) <= LeaveTiming.voiceRefreshBound else { return false }
        if let old = plan {
            let moved = LeaveContext.statedTimeMoved(from: old, to: new, by: LeaveTiming.askedUpdateMove)
            guard moved || LeaveContext.shape(plan: old, unavailable: nil) != LeaveContext.shape(plan: new, unavailable: nil) else {
                return false
            }
        }
        plan = new
        unavailable = nil
        updated = true
        return true
    }
}

// MARK: - L9: what the conversation keeps and builds (design §4.2, critique B11; the cal critique's B1)

extension LeaveVoice {
    /// Design §4.2: while the leave card he asked for is up, the model's own `show_card` of these kinds is kept off (it
    /// would replace the card with the same answer): the weather and time card's three, and points. Choices still go.
    static let modelCardKindsKept: Set<String> = ["fact", "answer", "figure", "points"]
}

/// L9: one conversation's leave question per wearer turn and the card he asked for (one per turn). The conversation
/// claims both synchronously, before any await (the cal critique's B1), so a model `show_card`, the card fallback or the
/// weather and time card arriving meanwhile sees the claim. ToolRouter's session reset clears it (plan issue 14).
struct LeaveTurnBook: Equatable, Sendable {
    struct Card: Equatable, Sendable {
        var turn: Int
        /// nil while on its way; then whether it went up.
        var sent: Bool?
        /// The lens frame it went up as (the update's, once that replaced it).
        var frameId: String?
        /// Critique B11: the one in-place update was used (whether or not it went).
        var updated = false
    }

    /// The turn whose words asked a leave question, and the form (`leave_voice.form`).
    private(set) var askedTurn: Int?
    private(set) var askedForm: LeaveIntent.Form?
    private(set) var card: Card?

    init() {}

    func asked(turn: Int) -> Bool { askedTurn == turn }

    mutating func noteAsked(turn: Int, form: LeaveIntent.Form) {
        askedTurn = turn
        askedForm = form
    }

    /// Claims `turn`'s card; false when the turn already has one.
    mutating func claimCard(turn: Int) -> Bool {
        guard card?.turn != turn else { return false }
        card = Card(turn: turn)
        return true
    }

    /// The first send of `turn`'s card came back (a send for an older claim is ignored).
    mutating func noteSent(turn: Int, frameId: String?, sent: Bool) {
        guard card?.turn == turn else { return }
        card?.sent = sent
        if sent { card?.frameId = frameId }
    }

    /// The card he asked for went up and is still the lens's card (`currentCardId`): "The leave card is on the lens."
    /// Done, another card or its 60 s end that.
    func onLens(currentCardId: String?) -> Bool {
        guard let card, card.sent == true, let id = card.frameId else { return false }
        return id == currentCardId
    }

    /// Critique B11: `turn`'s card may be updated in place: it is still the lens's card (a card that left is never
    /// brought back) and its one update is unused.
    func mayUpdate(turn: Int, currentCardId: String?) -> Bool {
        guard let card, card.turn == turn, !card.updated else { return false }
        return onLens(currentCardId: currentCardId)
    }

    /// The update went up as a new frame, or did not (the card it would have replaced stays); either way it was the one.
    mutating func noteUpdated(turn: Int, frameId: String?, sent: Bool) {
        guard card?.turn == turn else { return }
        card?.updated = true
        if sent { card?.frameId = frameId }
    }

    mutating func reset() {
        askedTurn = nil
        askedForm = nil
        card = nil
    }
}

extension LeaveAskedCard {
    /// L9: the lens card at `now` (the send; the relative hero is the phone's own minutes, plan issue 15): the asked kind
    /// from the plan, else "No travel time" and why, in the clock the line was latched in. nil only with neither, which
    /// the latch never holds.
    func lensCard(now: Date) -> LensLeave? {
        if let plan { return LeaveCardBuilder.card(.asked, plan: plan, now: now, zone: zone, uses24h: uses24h) }
        guard let unavailable else { return nil }
        return LeaveCardBuilder.unknownCard(reason: unavailable, trip: trip, zone: zone, uses24h: uses24h)
    }
}
