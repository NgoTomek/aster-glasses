// Wave 2 leave-now L7 (docs/wave2/leave-now-design.md §4.1, critique A4, A5, B6, B9, C3; plan issue 15): the "Leave:"
// context line and its latch, pure.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// - `LeaveContext.line` is what the voice model gets in the context block about the next trip: when to leave, by clock
//   time only ("by 09:41", "arrive about 10:06"; never "in N min", because the block's "Now:" can be 10 min old, plan issue
//   15), the travel time, the line status and where the time came from, then how to use it: "Say clock times for leave
//   questions; no search." It never names the origin: no station, stop or place he leaves from (critique A5). Without the
//   title (Memory off or off the record) it reads "for your 10:00", with no title and no place. It estimates at most 48
//   tokens (critique A4): the place goes first, then a good-service status, then the title is cut short, then it goes, then
//   an alert status, then the source. Urgent (leaving within 60 min, late or underway; with no travel time, the event
//   within 60 min) it ends "Mention only if asked." (critique B9), and ConversationContext keeps it outside the budget.
// - `LeaveContextLatch` keeps the line (critique A4). It is rebuilt only when a time it states moves 2 min or more (the
//   leave time, and the arrival whenever the line states one: late, on the way, or a back-to-back trip he will reach after
//   its start), when the stage as the line words it, the travel mode (walk or transit, the route's lines, a line on an
//   alert), the urgency or the trip changes, or when the latched check is more than 10 min old. So walking-time jitter
//   never re-sends the session instructions. `update` says when the text (with or without the title) or the urgency
//   changed: L10 publishes that as onContextLineChanged and L11 turns it into a context send. The snapshot keeps the plan
//   the model was given, which the card he asks for shows (critique B11, LeaveVoice).
//
// Nothing here logs. Nothing here is hardware-verified.

import Foundation

/// The "Leave:" line for the context block (design §4.1).
struct LeaveContextLine: Equatable, Sendable {
    var text: String
    /// Outside the token budget and ending "Mention only if asked."
    var urgent: Bool
}

enum LeaveContext {
    /// Critique A4: the line never estimates over this (urgent, it sits outside the budget).
    static let maxTokens = LeaveTiming.urgentLineMaxTokens
    /// How the model uses the line (design §4.1; plan issue 15: clock times, never minutes from a stale "Now:").
    static let tail = "Say clock times for leave questions; no search."
    /// Critique B9: an urgent line is there to answer him, not to bring the trip up.
    static let onlyIfAsked = "Mention only if asked."
    static let titleMaxCharacters = 40
    static let shortTitleMaxCharacters = 20
    static let placeMaxCharacters = 30
    /// TfL "Good Service" (10) and "No Issues" (18) (`/Line/Meta/Severity`); the alert set is LeavePushPolicy's.
    static let goodSeverities: Set<Int> = [10, 18]

    /// How the line words the plan's stage. The latch rebuilds the line when it changes: "soon", the heads-up and the
    /// leave time itself all read "by 09:41", so the jitter around their edges never re-sends.
    enum Shape: Equatable, Sendable {
        /// Up to 3 min after the leave time: "by 09:41" ("at 10:00" back-to-back).
        case leave
        /// "now; arrive about 10:06".
        case late
        /// "on the way …; arrive about 09:58".
        case underway
        /// "already there".
        case there
        /// No travel time, and why.
        case unknown(LeaveUnavailable)
    }

    /// Design §4.1: the title only with Memory on and the conversation on the record, the schedule line's gate
    /// (ConversationController.buildContext).
    static func includesTitle(memoryEnabled: Bool, offRecord: Bool) -> Bool {
        memoryEnabled && !offRecord
    }

    /// The line for the next trip at `now`: from its plan, else from why there is none. nil: no trip, or it started more
    /// than 15 min ago.
    static func line(plan: LeavePlan?, unavailable: LeaveUnavailable?, trip: LeaveTrip?, includeTitle: Bool, now: Date,
                     zone: TimeZone, uses24h: Bool) -> LeaveContextLine? {
        guard let trip = plan?.trip ?? trip, let shape = shape(plan: plan, unavailable: unavailable) else { return nil }
        let urgent = isUrgent(plan: plan, trip: trip, now: now)
        return LeaveContextLine(text: text(shape, plan: plan, trip: trip, urgent: urgent, includeTitle: includeTitle, zone: zone,
                                           uses24h: uses24h),
                                urgent: urgent)
    }

    static func shape(plan: LeavePlan?, unavailable: LeaveUnavailable?) -> Shape? {
        guard let plan else { return unavailable.map(Shape.unknown) }
        switch plan.stage {
        case .later, .soon, .headsUp, .now: return .leave
        case .late: return .late
        case .underway: return .underway
        case .there: return .there
        case .gone: return nil
        }
    }

    /// Design §4.1: leaving within 60 min, late or underway. With no travel time: the event within 60 min.
    static func isUrgent(plan: LeavePlan?, trip: LeaveTrip, now: Date) -> Bool {
        guard let plan else { return trip.start.timeIntervalSince(now) <= LeaveTiming.urgentWithin }
        switch plan.stage {
        case .now, .late, .underway: return true
        case .there, .gone: return false
        case .later, .soon, .headsUp: return plan.leaveAt.timeIntervalSince(now) <= LeaveTiming.urgentWithin
        }
    }

    /// The time the line states, held within 2 min by the latch: the leave time; late or on the way, the arrival (which
    /// moves with the clock once he is late).
    static func anchor(_ plan: LeavePlan) -> Date? {
        switch plan.stage {
        case .later, .soon, .headsUp, .now: return plan.leaveAt
        case .late, .underway: return plan.etaArrive
        case .there, .gone: return nil
        }
    }

    /// The arrival the line states, if any: late or on the way, and before that whenever he would get there after the
    /// start ("…; 10 min walk, arrive about 10:10": back-to-back, he leaves at the other event's end whatever the walk).
    static func statedArrival(_ plan: LeavePlan) -> Date? {
        switch plan.stage {
        case .late, .underway: return plan.etaArrive
        case .later, .soon, .headsUp, .now: return plan.lateMinutes > 0 ? plan.etaArrive : nil
        case .there, .gone: return nil
        }
    }

    /// A time the line states moved by `move` or more from `old` to `new`: the anchor, or the arrival when either line
    /// states one (a back-to-back leave time stays at the other event's end while the walk, and so the arrival, moves). The
    /// latch and the card he asks for both go by it, so they stay in step.
    static func statedTimeMoved(from old: LeavePlan, to new: LeavePlan, by move: TimeInterval) -> Bool {
        if let a = anchor(old), let b = anchor(new), abs(b.timeIntervalSince(a)) >= move { return true }
        guard statedArrival(old) != nil || statedArrival(new) != nil else { return false }
        return abs(new.etaArrive.timeIntervalSince(old.etaArrive)) >= move
    }

    /// The source time: the oldest check of what the line states (critique C3).
    static func checkedAt(_ plan: LeavePlan) -> Date {
        ([plan.checkedAt, plan.route.checkedAt] + plan.statuses.map(\.checkedAt)).min() ?? plan.checkedAt
    }

    // MARK: Words

    /// What may stay in the line, most to least.
    private struct Detail {
        var place = true
        var goodStatus = true
        /// The title's length; nil: "your 10:00".
        var title: Int? = LeaveContext.titleMaxCharacters
        var alertStatus = true
        var source = true
    }

    /// The shortening steps (critique A4): the place (the card shows it), a good-service status, the long title, the title,
    /// an alert status, the source.
    private static let details: [Detail] = [
        Detail(),
        Detail(place: false),
        Detail(place: false, goodStatus: false),
        Detail(place: false, goodStatus: false, title: shortTitleMaxCharacters),
        Detail(place: false, goodStatus: false, title: nil),
        Detail(place: false, goodStatus: false, title: nil, alertStatus: false),
        Detail(place: false, goodStatus: false, title: nil, alertStatus: false, source: false),
    ]

    /// The line's text with its latched urgency (`LeaveContextLatch.Snapshot` renders through this).
    static func text(_ shape: Shape, plan: LeavePlan?, trip: LeaveTrip, urgent: Bool, includeTitle: Bool, zone: TimeZone,
                     uses24h: Bool) -> String {
        let end = urgent ? " " + onlyIfAsked : ""
        var last: (facts: String, instruction: String) = ("", end)
        for detail in details {
            let s = sentence(shape, plan: plan, trip: trip, detail: detail, includeTitle: includeTitle, zone: zone, uses24h: uses24h)
            let instruction = (s.tail ? " " + tail : "") + end
            if ConversationContext.estimateTokens(s.facts + instruction) <= maxTokens { return s.facts + instruction }
            last = (s.facts, instruction)
        }
        // Only a line name the wire made long is left: the facts are cut at a word, and the instruction always stays.
        var words = last.facts.split(separator: " ").map(String.init)
        while words.count > 2, ConversationContext.estimateTokens(words.joined(separator: " ") + "…" + last.instruction) > maxTokens {
            words.removeLast()
        }
        return words.joined(separator: " ") + "…" + last.instruction
    }

    /// One shape's sentence at one level of detail; `tail`: it carries the "Say clock times…" instruction.
    private static func sentence(_ shape: Shape, plan: LeavePlan?, trip: LeaveTrip, detail d: Detail, includeTitle: Bool,
                                 zone: TimeZone, uses24h: Bool) -> (facts: String, tail: Bool) {
        func clock(_ date: Date) -> String { LeaveNotices.clock(date, zone: zone, uses24h: uses24h) }
        let noPlace = event(trip, place: nil, detail: d, includeTitle: includeTitle, zone: zone, uses24h: uses24h)
        if case .unknown(let why) = shape {
            return ("Leave: travel time to " + noPlace + " unknown (" + reason(why) + ").", false)
        }
        // Every other shape comes from a plan (`shape(plan:unavailable:)`).
        guard let plan else { return ("Leave: travel time to " + noPlace + " unknown.", false) }
        let status = statusText(plan, detail: d)
        let source = d.source ? self.source(plan, zone: zone, uses24h: uses24h) : nil
        switch shape {
        case .leave, .unknown:   // .unknown has returned above
            let withPlace = event(trip, place: placeName(plan.place.name), detail: d, includeTitle: includeTitle, zone: zone,
                                  uses24h: uses24h)
            var s = "Leave: " + (plan.backToBack ? "at " : "by ") + clock(plan.leaveAt) + " for " + withPlace + "; "
                + LeaveNotices.travelPhrase(plan.route)
            if let status { s += ", " + status }
            if plan.lateMinutes > 0 { s += ", arrive about " + clock(plan.etaArrive) }
            if let source { s += " (" + source + ")" }
            return (s + ".", true)
        case .late:
            let late = plan.lateMinutes > 0 ? "\(plan.lateMinutes) min late" : nil
            let inner = [late, status].compactMap { $0 }.joined(separator: ", ")
            return ("Leave: now; arrive about " + clock(plan.etaArrive) + " for " + noPlace
                        + bracket([inner.isEmpty ? nil : inner, source]) + ".", true)
        case .underway:
            return ("Leave: on the way to " + noPlace + "; arrive about " + clock(plan.etaArrive) + bracket([status, source]) + ".",
                    true)
        case .there:
            return ("Leave: already there for " + noPlace + ".", false)
        }
    }

    /// "10:00 ML lecture, Bush House" ("10:00?" hedged, "10:00 UK" in the timetable's own zone); "your 10:00" without the
    /// title.
    private static func event(_ trip: LeaveTrip, place: String?, detail d: Detail, includeTitle: Bool, zone: TimeZone,
                              uses24h: Bool) -> String {
        let time = LeaveNotices.eventTime(trip, zone: zone, uses24h: uses24h)
        guard includeTitle, let limit = d.title else { return "your " + time }
        let title = cut(trip.title, to: limit)
        guard !title.isEmpty else { return "your " + time }
        guard d.place, let place, !place.isEmpty, !title.lowercased().contains(place.lowercased()) else { return time + " " + title }
        return time + " " + title + ", " + place
    }

    /// The place's short name: its first line, before the first comma, cut at a word.
    private static func placeName(_ name: String) -> String? {
        let first = name.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let head = first.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let short = cut(head, to: placeMaxCharacters)
        return short.isEmpty ? nil : short
    }

    /// The route's status in full, as the line and the phone's search answer (LeaveVoice) say it.
    static func status(_ plan: LeavePlan) -> String? {
        statusText(plan, detail: Detail())
    }

    /// "severe delays" for the first ride's line, "Piccadilly: severe delays" for a later one; "good service" when every
    /// route line is good; nil for walking, MapKit and information-only statuses.
    private static func statusText(_ plan: LeavePlan, detail d: Detail) -> String? {
        if let alert = LeavePushPolicy.firstAlert(plan.statuses) {
            guard d.alertStatus else { return nil }
            let words = alert.description.lowercased()
            let ride = plan.route.legs.first { $0.mode != .walking }
            return ride?.lineId == alert.lineId ? words : alert.lineName + ": " + words
        }
        guard d.goodStatus, !plan.statuses.isEmpty, plan.statuses.allSatisfy({ goodSeverities.contains($0.severity) }) else {
            return nil
        }
        return "good service"
    }

    /// "Apple Maps 09:35", "TfL 09:23": who and when, the oldest check (critique C3).
    static func source(_ plan: LeavePlan, zone: TimeZone, uses24h: Bool) -> String {
        let who = plan.route.provider == .tfl ? "TfL" : "Apple Maps"
        return who + " " + LeaveNotices.clock(checkedAt(plan), zone: zone, uses24h: uses24h)
    }

    /// The card's reasons, in lower case (design §4.1).
    static func reason(_ why: LeaveUnavailable) -> String {
        switch why {
        case .locationOff: return "location off for Aster"
        case .preciseOff: return "precise location off"
        case .locationNotReady: return "location not ready"
        case .placeNotFound: return "place not found"
        case .noRoute: return "no route found"
        }
    }

    private static func bracket(_ parts: [String?]) -> String {
        let kept = parts.compactMap { $0 }
        return kept.isEmpty ? "" : " (" + kept.joined(separator: "; ") + ")"
    }

    /// Words a cut never ends on ("Machine Learning and" -> "Machine Learning").
    private static let danglingWords: Set<String> = ["and", "&", "of", "the", "for", "in", "at", "to", "with", "a", "an", "on",
                                                     "-", "–", "—", "·", "/", ":"]

    /// `text` with its spaces tidied, cut at a word to `limit` characters (a single long word is cut hard).
    static func cut(_ text: String, to limit: Int) -> String {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var kept: [String] = []
        var length = 0
        for w in words {
            let next = length + (kept.isEmpty ? 0 : 1) + w.count
            if next > limit { break }
            kept.append(w)
            length = next
        }
        if kept.isEmpty, let first = words.first { kept = [String(first.prefix(limit))] }
        while kept.count > 1, let last = kept.last, danglingWords.contains(last.lowercased()) { kept.removeLast() }
        var out = kept.joined(separator: " ")
        while let c = out.last, ",;:-–—·&/(".contains(c) { out.removeLast() }
        return out.trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - The latch (critique A4)

/// The line as last given to the model. LeaveNowController (L10) feeds it every engine answer and publishes a change.
struct LeaveContextLatch: Equatable, Sendable {
    /// What the line was built from when it was latched.
    struct Snapshot: Equatable, Sendable {
        var trip: LeaveTrip
        /// The plan the model was given: the card he asks for shows it (critique B11).
        var plan: LeavePlan?
        var unavailable: LeaveUnavailable?
        var shape: LeaveContext.Shape
        var urgent: Bool
        var zone: TimeZone
        var uses24h: Bool
        /// When it was latched.
        var at: Date

        /// The line, with the title or without it (Memory off or off the record).
        func line(includeTitle: Bool) -> LeaveContextLine {
            LeaveContextLine(text: LeaveContext.text(shape, plan: plan, trip: trip, urgent: urgent, includeTitle: includeTitle,
                                                     zone: zone, uses24h: uses24h),
                             urgent: urgent)
        }

        /// The check the line states; with no travel time, when it was latched (the 10 min rule).
        var checkedAt: Date { plan.map(LeaveContext.checkedAt) ?? at }
    }

    private(set) var snapshot: Snapshot?

    init() {}

    /// The engine's latest answer at `now` (no trip: leave-now off or nothing ahead). True when the line, in either form,
    /// or its urgency changed: the conversation then re-sends its context.
    @discardableResult
    mutating func update(plan: LeavePlan?, unavailable: LeaveUnavailable?, trip: LeaveTrip?, now: Date, zone: TimeZone,
                         uses24h: Bool) -> Bool {
        let old = snapshot
        guard let trip = plan?.trip ?? trip, let shape = LeaveContext.shape(plan: plan, unavailable: unavailable) else {
            snapshot = nil
            return old != nil
        }
        let fresh = Snapshot(trip: trip, plan: plan, unavailable: unavailable, shape: shape,
                             urgent: LeaveContext.isUrgent(plan: plan, trip: trip, now: now), zone: zone, uses24h: uses24h, at: now)
        guard let old else {
            snapshot = fresh
            return true
        }
        guard Self.rebuilds(old, with: fresh, now: now) else { return false }
        snapshot = fresh
        return old.line(includeTitle: true) != fresh.line(includeTitle: true)
            || old.line(includeTitle: false) != fresh.line(includeTitle: false)
    }

    /// Critique A4's rule: a new trip, stage (as worded), travel mode or urgency; a stated time (the leave time, or an
    /// arrival either line states) moved 2 min or more; or the latched check more than 10 min old.
    static func rebuilds(_ old: Snapshot, with new: Snapshot, now: Date) -> Bool {
        if old.trip.key != new.trip.key || old.shape != new.shape || old.urgent != new.urgent { return true }
        if old.zone != new.zone || old.uses24h != new.uses24h { return true }
        if mode(old.plan) != mode(new.plan) { return true }
        if let a = old.plan, let b = new.plan, LeaveContext.statedTimeMoved(from: a, to: b, by: LeaveTiming.lineHysteresis) {
            return true
        }
        return now.timeIntervalSince(old.checkedAt) > LeaveTiming.lineMaxCheckedAge
    }

    /// How he travels, as the line says it: walk or transit, the route's lines, and whether one of them is on an alert.
    private static func mode(_ plan: LeavePlan?) -> String? {
        guard let plan else { return nil }
        let lines = plan.route.legs.compactMap(\.lineId).joined(separator: ",")
        return plan.route.kind.rawValue + "|" + lines + "|" + (LeavePushPolicy.lineAlert(plan.statuses) ? "alert" : "")
    }
}
