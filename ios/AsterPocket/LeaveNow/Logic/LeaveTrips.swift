// Wave 2 leave-now L3 (docs/wave2/leave-now-design.md §6.3-§6.4, critique B4, B5, B6, B14): the trips and the place
// rules.
//
// PURE FILE (Foundation + CryptoKit; compiled into AsterPocketTests). No EventKit here: the app-only reader (L10) maps
// each `EKEvent` into a `LeaveCalendarEvent` through `UpcomingSource`'s store, after `UpcomingSource.keeps(_:)`, and the
// timetable comes from `ScheduleResolver(snapshot:calendar: [], notes:zone:).occurrences(from:to:)`, read-only.
//
// - `LeaveTrips.trips` picks the located events. It skips first what he is not going to in person (each skip counted for
//   `leave_trips`), then folds a calendar copy into its timetable occurrence (the timetable copy is kept, with the
//   calendar's coordinate), and applies the spoken notes and hedges. It returns the trips ahead and, for the back-to-back
//   rule (critique B6), the events he is already at. On a locked, empty read the last real read stands in for the calendar.
// - `placeQuery` turns a trip into what the place search looks for (timetable rooms stripped, then the campus);
//   `isVaguePlace` and `acceptsSearchResult` are the critique B5 guards against a confident wrong place.
// - `tripKey` is the ledger and notification key: a hash prefix, never a title.
//
// Titles and places stay in memory for the lens and the masked voice context; nothing here logs, and `logData` holds codes
// and counts only. Nothing here is hardware-verified.

import CryptoKit
import Foundation

// MARK: - The calendar mirror

/// The EventKit fields leave-now needs (design §6.3, critique B14), as plain values. The notes are never kept: the reader
/// keeps only whether they hold a meeting link (`meetingLink(inNotes:)`).
struct LeaveCalendarEvent: Equatable, Sendable {
    /// `EKEventStatus`.
    enum Status: String, Equatable, Sendable {
        case none, confirmed, tentative, canceled
    }

    /// `EKParticipantStatus` of the attendee who is the current user.
    enum Participation: String, Equatable, Sendable {
        case unknown, pending, accepted, declined, tentative, delegated, completed
        case inProcess = "in_process"
    }

    /// The event's identifier (the reader's choice; part of the trip key, never shown).
    var id: String
    var title: String
    var start: Date
    var end: Date
    var allDay = false
    var location: String?
    /// `structuredLocation.title`, first line: the card's place name when the geo comes from it.
    var placeTitle: String?
    /// `structuredLocation.geoLocation`, when set (exact).
    var geo: LeaveCoordinate?
    /// `url.host`.
    var urlHost: String?
    /// The notes hold a call link (computed by the reader with `meetingLink(inNotes:)`; the notes themselves are dropped).
    var hasMeetingLink = false
    var status: Status = .none
    /// nil: not an invitation (his own event).
    var myParticipantStatus: Participation?
    /// "Show as free" (`availability == .free`).
    var availabilityFree = false
    var calendarId = ""
    var isBirthday = false
    var isHolidaySubscription = false

    /// Hosts of a video-call link (design §6.3) and their subdomains ("uni.zoom.us").
    static let meetingHosts = ["zoom.us", "teams.microsoft.com", "teams.live.com", "meet.google.com", "webex.com",
                               "facetime.apple.com"]

    /// The notes hold a call link. The reader calls this and keeps only the answer.
    static func meetingLink(inNotes notes: String?) -> Bool {
        guard let text = notes?.lowercased(), !text.isEmpty else { return false }
        return meetingHosts.contains { text.contains($0) }
    }

    /// `host` is a call service or one of its subdomains.
    static func isMeetingHost(_ host: String?) -> Bool {
        guard let h = host?.lowercased(), !h.isEmpty else { return false }
        return meetingHosts.contains { h == $0 || h.hasSuffix("." + $0) }
    }
}

// MARK: - Results

/// Why an event is not a trip (`leave_trips` counts, codes only).
enum LeaveTripSkip: String, CaseIterable, Sendable {
    case allDay = "all_day"
    case birthday
    /// A holiday subscription calendar (B14's default; other subscriptions, a timetable ICS among them, are kept).
    case holiday
    /// A calendar he took out in Settings › Time to leave › Calendars (B14).
    case excluded
    case cancelled
    case declined
    /// An invitation he has not answered (B14).
    case pending
    /// A video or phone call with no place to go.
    case online
    /// "Show as free" without a structured geo.
    case free
    /// No location text (a timetable entry without a room too).
    case noPlace = "no_place"
}

/// One read of the trips.
struct LeaveTripsRead: Equatable, Sendable {
    /// Located trips ahead (start within 4 h, started less than 10 min ago), soonest first, then the resolver's rank. The
    /// proactive path takes the first that is not ask-only (critique B4: an ask-only trip is answered when asked, never
    /// pushed); the engine reads the rest for the next trip once one is over.
    var trips: [LeaveTrip]
    /// Critique B6: the located events he is attending that have started (start ≤ now) and still run or ended less than an
    /// hour ago (the calendar read's own back window), with no 10 min cut-off; never an ask-only occurrence. The lecture he
    /// is sitting in holds the next trip's heads-up until it ends, and keeps it a heads-up after it ends (never now or
    /// late): were it dropped at its end, the plan would fall back to its earlier leave time, and "late", at that moment.
    var earlier: [LeaveTrip] = []
    /// How many events each rule skipped, over everything read (the stand-in read too, when locked).
    var skipped: [LeaveTripSkip: Int] = [:]
    /// Calendar events folded into a timetable occurrence.
    var merged = 0
    /// The cal critique's B5: a locked phone read an empty calendar, so the last real read stood in for it.
    var lockedEmpty = false

    /// Every located event of the read, started or ahead, each once (`earlier`, then `trips`): what
    /// `LeavePlanInputs.others` takes for the back-to-back rule.
    var located: [LeaveTrip] {
        var seen = Set<String>()
        return (earlier + trips).filter { seen.insert($0.key).inserted }
    }

    /// The `leave_trips` probe fields under design §9's names (the engine adds `trigger`), plus `earlier`, `ask_only` and
    /// `merged`: codes and counts only, never a title or a place.
    var logData: [String: JSONValue] {
        var d: [String: JSONValue] = [
            "count": .int(trips.count),
            "calendar": .int(trips.filter { $0.source == .calendar }.count),
            "timetable": .int(trips.filter { $0.source == .timetable }.count),
            "earlier": .int(earlier.count),
            "ask_only": .int(trips.filter(\.askOnly).count),
            "merged": .int(merged),
            "locked_empty": .bool(lockedEmpty),
        ]
        for skip in LeaveTripSkip.allCases { d["skipped_" + skip.rawValue] = .int(skipped[skip, default: 0]) }
        return d
    }
}

/// What the place search looks for (design §6.4, critique B5).
struct LeavePlaceQuery: Equatable, Sendable {
    /// The text for MKLocalSearch / CLGeocoder ("Bush House, Strand Campus").
    var search: String
    /// What a result's name or address must share tokens with: the place without the campus hint, or the campus itself.
    var match: String
    /// The timetable room gave nothing searchable, so this is the campus (design §6.4 step 5).
    var campus: Bool
}

// MARK: - Trips

enum LeaveTrips {
    /// The trips from one calendar read and the timetable (design §6.3).
    ///
    /// - `calendar`: the mirror of the read (now − 1 h to now + 12 h).
    /// - `timetable`: `ScheduleOccurrence`s for the same span from a resolver with no calendar of its own.
    /// - `previousCalendar` / `protectedDataAvailable`: a locked phone reads EventKit as empty. Then the mirror of the last
    ///   read that was not a locked, empty one stands in for the calendar, so its trips are kept rather than cancelled,
    ///   while the timetable is read fresh and merged as usual. The reader passes `[]` when calendar access is not full.
    /// - `zone`: the phone's zone (the notes' wall times, the zone tags, the weekday rank).
    static func trips(calendar: [LeaveCalendarEvent], timetable: [ScheduleOccurrence],
                      previousCalendar: [LeaveCalendarEvent] = [], protectedDataAvailable: Bool = true,
                      excludedCalendarIds: Set<String> = [], now: Date, zone: TimeZone) -> LeaveTripsRead {
        let lockedEmpty = !protectedDataAvailable && calendar.isEmpty && !previousCalendar.isEmpty
        var skipped: [LeaveTripSkip: Int] = [:]
        // 1. Skip first: an event that would not itself be a located trip never merges into, lends its place to, or
        //    confirms a timetable occurrence.
        var located: [LeaveCalendarEvent] = []
        for e in lockedEmpty ? previousCalendar : calendar {
            if let why = skipReason(e, excluded: excludedCalendarIds) {
                skipped[why, default: 0] += 1
            } else {
                located.append(e)
            }
        }
        // 2. Merge second: a calendar copy within ±5 min and `ScheduleText.calendarSame` folds into its occurrence.
        var mergedInto: [Int: LeaveCalendarEvent] = [:]
        var folded = Set<Int>()
        for (i, occurrence) in timetable.enumerated() where !occurrence.allDay {
            let match = located.indices.first { j in
                !folded.contains(j) && abs(located[j].start.timeIntervalSince(occurrence.start)) <= LeaveTiming.mergeWindow
                    && ScheduleText.calendarSame(occurrence.title, located[j].title)
            }
            if let j = match {
                folded.insert(j)
                mergedInto[i] = located[j]
            }
        }

        var all: [LeaveTrip] = []
        // 3. Timetable trips: the timetable copy is kept; a merged calendar copy lends its coordinate, and its place when
        //    the room gives no building.
        for (i, occurrence) in timetable.enumerated() {
            if occurrence.allDay {
                skipped[.allDay, default: 0] += 1
                continue
            }
            let copy = mergedInto[i]
            let room = (occurrence.shownLocation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let calendarPlace = copy.map(placeText) ?? ""
            guard !room.isEmpty || !calendarPlace.isEmpty || copy?.geo != nil else {
                skipped[.noPlace, default: 0] += 1
                continue
            }
            // Critique B4: the spoken time moves the start (the end keeps the length); the spoken room replaces the room.
            let shown = occurrence.lensEvent(zone: zone)
            let moved = shown.start.timeIntervalSince(occurrence.start)
            let building = stripRoom(room)
            // Known limit: a linked spoken note makes the resolver's reason `.note`, which hides a derived weeks or cycle
            // doubt, so such an occurrence is not ask-only.
            let doubtfulWeek = occurrence.checkReason == .weeks || occurrence.checkReason == .cycle
            let source = occurrence.entryId?.uuidString ?? occurrence.setId?.uuidString ?? "timetable"
            all.append(LeaveTrip(key: tripKey(sourceId: "timetable:" + source, start: occurrence.start),
                                 title: occurrence.title, start: shown.start, end: occurrence.end.addingTimeInterval(moved),
                                 placeText: building.isEmpty ? calendarPlace : building, placeTitle: copy?.placeTitle,
                                 geo: copy?.geo, source: .timetable, hedged: shown.hedged, askOnly: doubtfulWeek && copy == nil,
                                 zoneId: shown.zoneId, zoneTag: shown.zoneTag))
        }
        // 4. Calendar trips.
        for (j, e) in located.enumerated() where !folded.contains(j) {
            let title = e.title.trimmingCharacters(in: .whitespacesAndNewlines)
            all.append(LeaveTrip(key: tripKey(sourceId: "calendar:" + e.id, start: e.start), title: title.isEmpty ? "Event" : title,
                                 start: e.start, end: e.end, placeText: placeText(e), placeTitle: e.placeTitle, geo: e.geo,
                                 source: .calendar))
        }

        // 5. The trips ahead: start ≤ now + 4 h and start + 10 min > now.
        let ahead = all.filter {
            $0.start.timeIntervalSince(now) <= LeaveTiming.lookahead && $0.start.addingTimeInterval(LeaveTiming.startedGrace) > now
        }
        // 6. Critique B6: started, and still running or over for less than the read's back window; never ask-only.
        let earlier = all.filter { t in
            guard !t.askOnly, t.start <= now, let end = t.end else { return false }
            return end > now.addingTimeInterval(-LeaveTiming.calendarReadBefore)
        }
        return LeaveTripsRead(trips: ahead.sorted { inOrder($0, $1, zone: zone) },
                              earlier: earlier.sorted { inOrder($0, $1, zone: zone) }, skipped: skipped, merged: folded.count,
                              lockedEmpty: lockedEmpty)
    }

    /// The first rule that keeps an event from being a located trip, in design §6.3's order: what keeps him away (B14;
    /// cancelled and declined mirror `UpcomingSource.keeps(_:)`, which the reader already applies), then a call, "show as
    /// free" without a geo, and no place.
    static func skipReason(_ e: LeaveCalendarEvent, excluded: Set<String>) -> LeaveTripSkip? {
        if e.allDay { return .allDay }
        if e.isBirthday { return .birthday }
        if e.isHolidaySubscription { return .holiday }
        if excluded.contains(e.calendarId) { return .excluded }
        if e.status == .canceled { return .cancelled }
        if e.myParticipantStatus == .declined { return .declined }
        if e.myParticipantStatus == .pending { return .pending }
        if isOnline(e) { return .online }
        if e.availabilityFree && e.geo == nil { return .free }
        if physicalLocation(e.location).isEmpty && e.geo == nil { return .noPlace }
        return nil
    }

    /// A calendar event's place text: its location without the call parts, else the structured location's title.
    private static func placeText(_ e: LeaveCalendarEvent) -> String {
        let place = physicalLocation(e.location)
        return place.isEmpty ? (e.placeTitle ?? "") : place
    }

    /// Start, then `ScheduleResolver.rank` (timetable first on a weekday, the calendar at the weekend), then the key.
    private static func inOrder(_ a: LeaveTrip, _ b: LeaveTrip, zone: TimeZone) -> Bool {
        if a.start != b.start { return a.start < b.start }
        let ra = rank(a, zone: zone), rb = rank(b, zone: zone)
        if ra != rb { return ra < rb }
        return a.key < b.key
    }

    /// `ScheduleResolver.rank` for trips: on a weekday (in `zone`) the timetable ranks first, at the weekend the calendar.
    static func rank(_ trip: LeaveTrip, zone: TimeZone) -> Int {
        let weekday = LocalDay.of(trip.start, in: zone).isoWeekday <= 5
        let calendar = trip.source == .calendar
        return weekday ? (calendar ? 1 : 0) : (calendar ? 0 : 1)
    }

    // MARK: Online events

    /// Locations that are only a call (design §6.3), matched whole once case, accents and punctuation are folded and a
    /// trailing meeting ID, passcode or dial-in number is dropped. A call word inside a real place never counts ("Meet at
    /// King's Cross", "Teams Room 4.01, Bush House", "Online Learning Centre"), nor does a bare "Meet".
    static let callNames: Set<String> = [
        "zoom", "zoom meeting", "zoom call", "teams", "teams meeting", "teams call", "microsoft teams", "microsoft teams meeting",
        "ms teams", "google meet", "google hangouts", "hangouts", "webex", "webex meeting", "cisco webex", "facetime",
        "facetime call", "facetime audio", "facetime video", "skype", "skype call", "online", "online meeting", "online call",
        "virtual", "virtual meeting", "phone", "phone call", "telephone", "call", "video call", "conference call", "dial in",
    ]

    /// What follows a call name in a location: "Zoom Meeting ID: 812 3456 7890", "Phone: 020 7946 0000".
    private static let callTailWords: Set<String> = ["id", "passcode", "password", "pin", "code"]

    /// A video or phone call he does not travel to: every part of the location is a link or a call, or there is no place
    /// but the URL or the notes hold a call link. A real place plus a call link (hybrid) is not online, and a structured
    /// geo never is.
    static func isOnline(_ e: LeaveCalendarEvent) -> Bool {
        if e.geo != nil { return false }
        let parts = locationParts(e.location)
        if parts.contains(where: { !isCallPart($0) }) { return false }
        if !parts.isEmpty { return true }
        return LeaveCalendarEvent.isMeetingHost(e.urlHost) || e.hasMeetingLink
    }

    /// The location without its call parts ("Bush House (S) 2.01; Microsoft Teams Meeting" -> "Bush House (S) 2.01"); a
    /// one-part location is returned as written (trimmed), or empty when it is a call.
    static func physicalLocation(_ text: String?) -> String {
        locationParts(text).filter { !isCallPart($0) }.joined(separator: "; ")
    }

    private static func locationParts(_ text: String?) -> [String] {
        (text ?? "").split(whereSeparator: { $0 == ";" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// One part of a location is a call: a link, a call host, or a whole call name.
    private static func isCallPart(_ part: String) -> Bool {
        let lower = part.lowercased()
        if lower.contains("://") || lower.hasPrefix("www.") { return true }
        if LeaveCalendarEvent.meetingHosts.contains(where: { lower.contains($0) }) { return true }
        var words = placeWords(part)
        while words.count > 1, let last = words.last, last.contains(where: \.isNumber) || callTailWords.contains(last) {
            words.removeLast()
        }
        return callNames.contains(words.joined(separator: " "))
    }

    // MARK: Places (design §6.3 rule 5, §6.4)

    /// A timetable room code stripped to the building: tokens with a digit, "Room", "Rm" and short codes such as "(S)" go
    /// ("Bush House (S) 2.01" -> "Bush House"; "1.12" -> ""). A room note's "?" goes too.
    static func stripRoom(_ text: String) -> String {
        var kept: [String] = []
        for raw in text.replacingOccurrences(of: "?", with: " ").split(whereSeparator: \.isWhitespace) {
            let token = String(raw)
            if token.contains(where: \.isNumber) { continue }
            let bare = token.trimmingCharacters(in: .punctuationCharacters).lowercased()
            if bare == "room" || bare == "rm" { continue }
            if isShortCode(token) { continue }
            kept.append(token)
        }
        return kept.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ",;:-/").union(.whitespaces))
    }

    /// "(S)", "(NE)": a one- or two-letter capital code in brackets.
    private static func isShortCode(_ token: String) -> Bool {
        let t = token.trimmingCharacters(in: CharacterSet(charactersIn: ",;:"))
        guard t.hasPrefix("("), t.hasSuffix(")"), t.count >= 3, t.count <= 4 else { return false }
        return t.dropFirst().dropLast().allSatisfy { $0.isUppercase && $0.isLetter }
    }

    /// What to search for, or nil for placeUnknown ("Place not found" when asked). A structured geo, when the trip has
    /// one, wins before any search (design §6.4 step 1).
    /// - calendar: the place as written, unless it is vague (no campus fallback);
    /// - timetable: the building with the campus appended; a room alone, or a vague building, is the campus; no campus
    ///   means placeUnknown.
    static func placeQuery(_ trip: LeaveTrip, campus: String?) -> LeavePlaceQuery? {
        let trimmedCampus = campus?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let campus: String? = trimmedCampus.isEmpty ? nil : trimmedCampus
        switch trip.source {
        case .calendar:
            let text = trip.placeText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !isVaguePlace(text) else { return nil }
            return LeavePlaceQuery(search: text, match: text, campus: false)
        case .timetable:
            let building = stripRoom(trip.placeText)
            if !building.isEmpty, !isVaguePlace(building) {
                return LeavePlaceQuery(search: campus.map { building + ", " + $0 } ?? building, match: building, campus: false)
            }
            guard let campus else { return nil }
            return LeavePlaceQuery(search: campus, match: campus, campus: true)
        }
    }

    // MARK: Critique B5

    /// Places a search would resolve to some point of interest with that word: a confident, wrong leave time. "home" is
    /// one too (`profileHome` is an area, not an address) until a places list lets him pin it.
    static let vaguePlaces: Set<String> = [
        "home", "house", "flat", "apartment", "place", "office", "work", "workplace", "desk", "library", "gym", "uni",
        "university", "college", "school", "campus", "class", "classroom", "lecture", "lecture hall", "lecture theatre",
        "lecture room", "seminar room", "meeting room", "conference room", "room", "lab", "hall", "halls", "canteen",
        "cafeteria", "cafe", "coffee", "coffee shop", "pub", "bar", "restaurant", "reception", "lobby", "station", "airport",
        "hospital", "clinic", "surgery", "doctor", "doctors", "dentist", "gp", "shop", "shops", "supermarket", "park",
        "town", "city", "centre", "center", "city centre", "town centre", "usual", "usual place", "here", "there",
        "somewhere", "outside", "tbc", "tba", "tbd",
    ]

    /// Given names and family words: a location that is only one ("Sarah", "Mum") is someone's place, not a venue. Names
    /// that are also London places (Victoria, Angel, Elizabeth, Albert, Alexandra) are left out.
    static let personWords: Set<String> = [
        "mum", "mom", "dad", "gran", "granny", "grandma", "grandpa", "nan", "nana", "auntie", "uncle",
        "oliver", "george", "harry", "jack", "jacob", "noah", "charlie", "muhammad", "mohammed", "thomas", "tom", "oscar",
        "william", "will", "james", "jim", "leo", "alfie", "henry", "joshua", "josh", "freddie", "archie", "ethan", "isaac",
        "alexander", "alex", "joseph", "joe", "edward", "ed", "samuel", "sam", "max", "logan", "lucas", "daniel", "dan",
        "theo", "arthur", "mason", "adam", "dylan", "benjamin", "ben", "finley", "sebastian", "ryan", "liam", "matthew",
        "matt", "chris", "christopher", "david", "dave", "michael", "mike", "john", "paul", "mark", "peter", "andrew",
        "andy", "rob", "robert", "richard", "nick", "nicholas", "luke", "jake", "olivia", "amelia", "isla", "ava", "mia",
        "lily", "isabella", "rosie", "sophia", "grace", "freya", "evie", "ella", "sophie", "emily", "poppy", "ruby",
        "chloe", "jessica", "jess", "emma", "hannah", "sarah", "laura", "lucy", "katie", "kate", "anna", "maria", "julia",
        "zara", "maya", "aisha", "fatima", "priya", "amy", "rachel", "rebecca", "becky", "megan", "holly", "eleanor",
        "ellie", "georgia", "lauren", "natalie", "beth",
    ]

    private static let homeWords: Set<String> = ["flat", "house", "place", "home", "room", "pad", "apartment"]
    private static let leadingWords: Set<String> = ["the", "my", "our", "a", "an", "his", "her", "their"]

    /// The location says nothing a map can find: a vague word, a room code alone, someone's place, or a bare first name.
    /// A full UK postcode alone is precise, though each of its words has a digit.
    static func isVaguePlace(_ text: String) -> Bool {
        let words = placeWords(text)
        guard !words.isEmpty else { return true }   // nothing but punctuation
        if isPostcode(text) { return false }
        var core = words
        while let first = core.first, leadingWords.contains(first), core.count > 1 { core.removeFirst() }
        if vaguePlaces.contains(core.joined(separator: " ")) { return true }
        // A room code alone ("Room 2.01", "2.01", "S2.01"); an outward postcode alone ("WC2B") is an area, so vague too.
        let rest = core.filter { $0 != "room" && $0 != "rm" }
        if rest.allSatisfy({ $0.contains(where: \.isNumber) || $0.count == 1 }) { return true }
        // Someone's place: "Tom's", "Mum's", "Tom's flat".
        if core.count == 2, core[1] == "s" { return true }
        if core.count == 3, core[1] == "s", homeWords.contains(core[2]) { return true }
        // A bare first name ("Sarah"); "The George" is a pub, so only without an article.
        if words.count == 1, personWords.contains(words[0]) { return true }
        return false
    }

    /// A full UK postcode and nothing else ("WC2B 4BG", "N1C 4QP", "SW1A 1AA"): the outward code (A9, A9A, A99, AA9, AA9A
    /// or AA99), then the inward code (9AA).
    static func isPostcode(_ text: String) -> Bool {
        let c = Array(text.uppercased().filter { !$0.isWhitespace })
        guard c.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return false }
        let inward = c.suffix(3), outward = c.dropLast(3)
        guard let first = inward.first, first.isNumber, inward.dropFirst().allSatisfy(\.isLetter) else { return false }
        let letters = outward.prefix(while: \.isLetter).count
        let rest = outward.dropFirst(letters)
        guard (1...2).contains(letters), let digit = rest.first, digit.isNumber, rest.count <= 2 else { return false }
        return true
    }

    /// Generic words a place name or address shares with everything nearby.
    static let placeStopWords: Set<String> = [
        "the", "a", "an", "of", "and", "at", "in", "on", "s", "london", "uk", "england", "united", "kingdom", "gb",
        "station", "underground", "rail",
    ]

    /// Critique B5: a search (or geocode) result counts only when its name or its address shares tokens with the place
    /// (Jaccard 0.5 or more on normalised, non-stop tokens) and it lies within 10 km of the fix or the campus.
    static func acceptsSearchResult(match: String, name: String?, address: String?, at coordinate: LeaveCoordinate,
                                    near anchors: [LeaveCoordinate]) -> Bool {
        guard anchors.contains(where: { $0.distance(to: coordinate) <= LeaveTiming.placeSearchRadius }) else { return false }
        let wanted = overlapTokens(match)
        guard !wanted.isEmpty else { return false }
        let best = [name, address].compactMap { $0 }.map { candidate -> Double in
            let got = overlapTokens(candidate)
            guard !got.isEmpty else { return 0 }
            return Double(wanted.intersection(got).count) / Double(wanted.union(got).count)
        }.max() ?? 0
        return best >= LeaveTiming.placeTokenOverlap
    }

    /// Lowercased letter-and-digit words with accents folded ("Café" -> "cafe"). Unlike `ScheduleText.words`, letters
    /// outside a-z count, so a place written in another script is still a place.
    private static func placeWords(_ text: String) -> [String] {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive],
                                  locale: Locale(identifier: "en_GB"))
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
        return words
    }

    /// Non-stop words with a trailing "s" folded the resolver's way, so "King's Cross" and "Kings Cross" agree.
    private static func overlapTokens(_ text: String) -> Set<String> {
        Set(placeWords(text).filter { !placeStopWords.contains($0) }.map(ScheduleText.rstripS).filter { !$0.isEmpty })
    }

    // MARK: Keys

    /// 16 hex characters of SHA-256("<source id>|<start, ISO 8601 in UTC>"): the ledger and notification key. The source
    /// id is "calendar:<event id>" or "timetable:<entry id>" (with the occurrence's own start, so a spoken note keeps it).
    static func tripKey(sourceId: String, start: Date) -> String {
        let digest = SHA256.hash(data: Data((sourceId + "|" + start.formatted(.iso8601)).utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
