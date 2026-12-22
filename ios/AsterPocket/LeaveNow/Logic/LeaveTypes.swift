// Wave 2 leave-now (docs/wave2/leave-now-design.md §6, §7.1, Appendix B, with its Critique): the pure leave types.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). No CoreLocation, MapKit, EventKit or UserNotifications
// here: the app-only shell (LeaveNow/*.swift) maps those frameworks' values into these plain ones, so every rule is tested
// hostless with synthetic data.
//
// Privacy (design §6.11, critique A5): his location never goes to aster-api or OpenAI; TfL gets it rounded to about
// 100 m. No title, place, coordinate, station or line name goes into a log. Coordinates are kept in memory only.
// Every constant in `LeaveTiming` is [HW]-unmeasured.

import Foundation

// MARK: - Places and fixes

/// A WGS-84 point (plain values; the shell maps `CLLocationCoordinate2D`).
struct LeaveCoordinate: Equatable, Hashable, Codable, Sendable {
    var latitude: Double
    var longitude: Double

    init(_ latitude: Double, _ longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    /// The point rounded to `decimals` places. 3 places (about 100 m) is all TfL ever gets (design D2, §6.11).
    func rounded(_ decimals: Int) -> LeaveCoordinate {
        let f = pow(10, Double(decimals))
        return LeaveCoordinate((latitude * f).rounded() / f, (longitude * f).rounded() / f)
    }

    /// The IUGG mean Earth radius, in metres.
    static let earthRadius: Double = 6_371_008.8

    /// Great-circle distance in metres (haversine).
    func distance(to other: LeaveCoordinate) -> Double {
        let rad = Double.pi / 180
        let dLat = (other.latitude - latitude) * rad
        let dLon = (other.longitude - longitude) * rad
        let h = sin(dLat / 2) * sin(dLat / 2)
            + cos(latitude * rad) * cos(other.latitude * rad) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * Self.earthRadius * asin(min(1, h.squareRoot()))
    }
}

/// One location fix (memory only, never on disk, never logged beyond an accuracy bucket).
struct LeaveFix: Equatable, Sendable {
    var coordinate: LeaveCoordinate
    /// Horizontal accuracy in metres (critique B3: the distance rules include it).
    var accuracy: Double
    var at: Date
}

/// Where the event is, once resolved (design §6.4). Kept in the place cache (`Codable`).
struct LeavePlace: Equatable, Codable, Sendable {
    enum Source: String, Equatable, Codable, Sendable {
        case geo, cache, search, geocode, campus
    }

    var coordinate: LeaveCoordinate
    /// The name the card shortens (design §2.3): the calendar's structured location title (first line), else the map
    /// item's name, else the location text before its first comma.
    var name: String
    var source: Source
}

// MARK: - Trips

/// The next event with a physical place (design §6.3; built by `LeaveTrips`).
struct LeaveTrip: Equatable, Sendable {
    enum Source: String, Equatable, Sendable {
        case calendar, timetable
    }

    /// 16 hex characters of SHA-256(source id + start ISO): the ledger and notification key. Never holds the title.
    var key: String
    /// The real title (lens only; model-facing text masks it, History and logs never hold it).
    var title: String
    var start: Date
    var end: Date?
    /// The location text to search for (a timetable room code already stripped to the building).
    var placeText: String
    /// The calendar's structured location title (first line), the card's place name when the geo comes from it.
    var placeTitle: String?
    /// The calendar's structured geo (exact), when it has one.
    var geo: LeaveCoordinate?
    var source: Source
    /// The timetable time is hedged: the card says "10:00?" and no follow-up goes up (critique B4).
    var hedged = false
    /// Critique B4: hedged by "check: weeks" with no calendar event to confirm it: answered when asked, never pushed.
    var askOnly = false
    /// A timetable whose zone is not the phone's shows its own wall time with a short tag ("10:00 UK").
    var zoneId: String?
    var zoneTag: String?
}

// MARK: - Routes

/// A TfL journey leg's mode (`mode.id`). MapKit transit gives no legs at all (design D3).
enum TransitMode: String, Equatable, Sendable, CaseIterable {
    case walking, tube, bus, overground, elizabethLine = "elizabeth-line", dlr, nationalRail = "national-rail", tram
    case other

    /// TfL's `mode.id`; anything unlisted is `.other`.
    init(tflId: String) {
        self = TransitMode(rawValue: tflId.lowercased()) ?? .other
    }
}

/// One leg of a transit journey (TfL; design Appendix A).
struct TransitLeg: Equatable, Sendable {
    var mode: TransitMode
    /// "piccadilly", "26" (`routeOptions[0].lineIdentifier.id`); nil for walking.
    var lineId: String?
    /// "Piccadilly", "26" (`routeOptions[0].name`); nil for walking.
    var lineName: String?
    var durationSeconds: Double
    var departAt: Date?
    /// The departure stop (lens only: never in model-facing text, critique A5).
    var fromName: String?
    var fromNaptan: String?
    /// The bus stop letter ("F"); "" or nil for the tube.
    var fromPlatform: String?
    /// `routeOptions[0].directions`: matches an arrival to the platform side.
    var directions: [String] = []
}

/// A transit journey as the planner sees it (TfL's `journeys[]`, mapped by the TfL wire). Plain values, so the planner
/// needs no TfL code (plan L4).
struct TransitJourney: Equatable, Sendable {
    var startAt: Date
    var arriveAt: Date
    var legs: [TransitLeg]

    var durationSeconds: Double { arriveAt.timeIntervalSince(startAt) }
    /// The walking time in the journey (the pick's tie-break: the shorter walk wins).
    var walkSeconds: Double { legs.filter { $0.mode == .walking }.reduce(0) { $0 + $1.durationSeconds } }
}

/// The chosen way there (design §6.5).
struct LeaveRoute: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case walk, transit
    }

    /// Who computed it (`leave_eta.provider`).
    enum Provider: String, Equatable, Sendable {
        case mapkitWalk = "mapkit_walk", mapkitTransit = "mapkit_transit", tfl = "tfl_journey"
    }

    var kind: Kind
    var travelSeconds: Double
    /// The transit departure (TfL `startDateTime`, MapKit `expectedDepartureDate`); nil when walking.
    var departAt: Date?
    /// The arrival a transit provider gave; nil when walking.
    var arriveAt: Date?
    var legs: [TransitLeg] = []
    /// Walking before the first transit stop, in seconds (platform timing).
    var walkToFirstStop: Double?
    /// Metres, when the provider gave one.
    var distance: Double?
    var provider: Provider
    /// The route's own checked time (provenance rule 5: never the send time).
    var checkedAt: Date

    /// Whole minutes, rounded up (a 13 min 20 s walk is "14 min").
    var travelMinutes: Int { Int((travelSeconds / 60).rounded(.up)) }
}

/// A transit line's status at a checked time (TfL `lineStatuses`, `/Line/Meta/Severity`).
struct LineStatus: Equatable, Sendable {
    /// "piccadilly", "26".
    var lineId: String
    /// "Piccadilly", "26", "Elizabeth line".
    var lineName: String
    var mode: TransitMode
    /// TfL `statusSeverity` (0-20).
    var severity: Int
    /// TfL `statusSeverityDescription` as given ("Severe Delays").
    var description: String
    var checkedAt: Date
}

/// Where to board (critique C2: behind `flagLeavePlatform`, after LN-H8's daytime captures).
struct PlatformInfo: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        /// Tube: from TfL Arrivals ("Eastbound - Platform 6").
        case tube
        /// Bus: the journey leg's stop letter.
        case bus
        /// Elizabeth line, Overground, Thameslink: TfL ArrivalDepartures.
        case rail
    }

    var kind: Kind
    /// "Platform 6" (the direction already removed), the stop letter "F", or "Platform 2".
    var platform: String
    /// The stop as TfL names it ("King's Cross St. Pancras Underground Station"); the card shortens it. nil for a bus.
    var stopName: String?
    /// The predicted departure from that platform or stop.
    var at: Date
    var checkedAt: Date
}

// MARK: - Plans

/// Where the plan stands (design §6.7, critique B3).
enum LeaveStage: String, Equatable, Codable, Sendable, CaseIterable {
    /// More than 30 min before the leave time.
    case later
    /// Within 30 min, before the heads-up.
    case soon
    /// Within the heads-up minutes.
    case headsUp = "heads_up"
    /// From the leave time to 3 min after it.
    case now
    /// 3 min or more after the leave time and before start + 15 min, not underway.
    case late
    /// A start-region exit, a fix 200 m or more from the origin (accuracy included), or riding / driving.
    case underway
    /// Within 150 m of the place (accuracy included), or a destination-region entry.
    case there
    /// 15 min after the start.
    case gone
}

/// Why there is no travel time (the card's and the context line's reason).
enum LeaveUnavailable: String, Equatable, Codable, Sendable, CaseIterable {
    case locationOff = "location_off"
    case preciseOff = "precise_off"
    case locationNotReady = "location_not_ready"
    case placeNotFound = "place_not_found"
    case noRoute = "no_route"
}

/// One plan for the next trip (design §6.7; built by `LeavePlanner`).
struct LeavePlan: Equatable, Sendable {
    var trip: LeaveTrip
    var place: LeavePlace
    var route: LeaveRoute
    /// When he must set off, rounded down to the minute.
    var leaveAt: Date
    /// The start minus the early minutes (0 inside another located event, critique B6).
    var arriveBy: Date
    /// When he gets there leaving at `leaveAt` (or leaving now, once late).
    var etaArrive: Date
    /// The route's transit lines (TfL), checked at their own times; empty for walking and MapKit.
    var statuses: [LineStatus] = []
    var platform: PlatformInfo?
    /// The route's own checked time. The card's source time is the oldest of everything it shows (critique C3).
    var checkedAt: Date
    /// Whole minutes late (0 when on time).
    var lateMinutes = 0
    var stage: LeaveStage
    /// The fix the routes were computed from: its age goes on the alert (critique B7), its point is the origin for the
    /// underway rule (critique B3). Memory only.
    var origin: LeaveFix?
    /// Critique B6: the end of another located event he is attending that the leave time falls inside (the latest, if
    /// several). The heads-up waits for it (`LeavePlanner.headsUpAt`), no now or late stage follows, and that trip's phone
    /// alert stays silent. nil: not back-to-back.
    var previousEventEnd: Date?

    /// Critique B6: the leave time falls inside another located event he is attending.
    var backToBack: Bool { previousEventEnd != nil }
}

// MARK: - Settings

/// The leave settings in effect (design §8), read from `ExperienceSettings`. Stored values outside what the screens offer
/// are held to a sane range, so the planner never sees a 0-minute heads-up or a 999-minute walk.
struct LeaveSettings: Equatable, Sendable {
    /// "Campus or workplace" is at most this long (the screen's limit).
    static let campusMaxCharacters = 60

    /// Settings › Personal › Time to leave.
    var enabled: Bool
    /// The developer kill switch (`flagLeaveNow`).
    var featureFlag: Bool
    var mode: LeaveMode
    var walkMaxMinutes: Int
    var earlyMinutes: Int
    var headsUpMinutes: Int
    var tfl: Bool
    var phoneAlert: Bool
    var phoneAlertSound: Bool
    var remindAtLeaveTime: Bool
    var campus: String?
    var excludedCalendarIds: Set<String>
    var searchShortcut: Bool
    var idleCards: Bool
    var background: Bool
    var windowTracking: Bool
    var lensReplacesAlert: Bool
    var platform: Bool

    /// Leave-now runs only with the user's switch AND the developer kill switch on. Off is complete and immediate: every
    /// part is on the phone.
    var active: Bool { enabled && featureFlag }

    init(_ x: ExperienceSettings) {
        enabled = x.leaveNow
        featureFlag = x.flagLeaveNow
        mode = x.leaveMode
        walkMaxMinutes = min(60, max(5, x.leaveWalkMaxMinutes))
        earlyMinutes = min(30, max(0, x.leaveEarlyMinutes))
        headsUpMinutes = min(15, max(1, x.leaveHeadsUpMinutes))
        tfl = x.leaveTfL
        phoneAlert = x.leavePhoneAlert
        phoneAlertSound = x.leavePhoneAlertSound
        remindAtLeaveTime = x.leaveRemindAtLeaveTime
        let trimmed = (x.leaveCampus ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        campus = trimmed.isEmpty ? nil
            : String(trimmed.prefix(Self.campusMaxCharacters)).trimmingCharacters(in: .whitespacesAndNewlines)
        excludedCalendarIds = Set(x.leaveExcludedCalendarIds)
        searchShortcut = x.flagLeaveSearchShortcut
        idleCards = x.flagLeaveIdleCards
        background = x.flagLeaveBackground
        windowTracking = x.flagLeaveWindowTracking
        lensReplacesAlert = x.flagLeaveLensReplacesAlert
        platform = x.flagLeavePlatform
    }
}

// MARK: - Triggers and surfaces

/// What woke the leave controller (design §6.2; critique F2 deferred background refresh).
enum LeaveTrigger: String, Equatable, Sendable, CaseIterable {
    case launch, foreground, timer
    case conversationStarted = "conversation_started"
    case wearerTurn = "wearer_turn"
    case floorFreed = "floor_freed"
    case voiceAsk = "voice_ask"
    case significantChange = "significant_change"
    case regionExit = "region_exit"
    case regionEnter = "region_enter"
    case calendarChanged = "calendar_changed"
    case scheduleChanged = "schedule_changed"
    case wearBegan = "wear_began"
    case wear
    case lensAvailable = "lens_available"
    case settingsChanged = "settings_changed"
    /// Developer › Leave-now › Check now (L11).
    case manual
    /// L12: Done on one of leave-now's own cards: the stage is seen, so its alert goes.
    case cardDone = "card_done"
    /// L14: the resting frame's leave card was seen (it went up while he was engaged, or he pinched Talk on it): the stage
    /// is seen, so its alert goes.
    case restingSeen = "resting_seen"
}

/// What the glasses and the phone can show right now (design §6.8, critique A1-A3 and B13). Built by AppModel; read by
/// the push policy.
struct LeaveSurface: Equatable, Sendable {
    /// A conversation is live and the lens is `.available` (not held by the probe; not "Show cards: Off").
    var conversationLensUp = false
    /// L14 (critique E: a content swap only): the resting `Mic off · Talk` frame is up on a started display outside a
    /// conversation, `IdleStartPolicy.wanted` holds (session started, lens attached, worn, hinge open, not hot, battery 20 %
    /// or more), he has not dismissed it and cards are shown (not "Show cards: Off"). The push policy also needs
    /// `flagLeaveIdleCards`.
    var restingWanted = false
    /// Not doffed and the hinge not closed ("unknown" counts as worn).
    var worn = false
    /// Critique A1: the don state is "donned" (never "unknown").
    var donned = false
    /// Critique A1: the lens availability is `.available`.
    var lensAvailable = false
    /// Critique A1: seconds since he spoke, pinched or donned; nil when unknown.
    var lastActivityAge: Double?
    /// Critique A1: the mic is open with keep-awake running.
    var micOpenKeepAwake = false
    /// Critique B13: hearing, thinking, speaking, connecting, looking, a pending create, a running delivery or an active
    /// response.
    var floorBusy = false
    var memoRecording = false
    /// Why the lens must not be covered (steps, checklist, paged list, picture, choices, an offer, the work banner, a look,
    /// a setup or pairing frame); nil when free.
    var lensBusy: String?
    /// Seconds since the last content card went up; nil when none.
    var freshCardAge: Double?
    var notificationsAllowed = false
    var appActive = false
    /// L12, critique A2: he dismissed the conversation's lens (two-finger Back). A card that comes due then goes to the
    /// phone, and its stage is declined (LeaveEngine, `LeavePushPolicy.declinedByDismissedLens`).
    var lensDismissed = false
}

/// The conversation's half of the surface (L12: ConversationController.leaveSurfaceParts), read in one main-actor turn.
struct LeaveConversationParts: Equatable, Sendable {
    var voice: VoiceState = .off
    /// Critique B13, `LeaveSurface.floorBusy`: somebody holds the floor, a result could not be delivered now, or a send is
    /// about to happen.
    var floorBusy = false
    var memoRecording = false
    /// Probe item 6 holds conversation frames off the lens.
    var heldByProbe = false
    /// The mic gate is open.
    var micOpen = false
}

/// What AppModel reads for the surface (L12; design §6.8 with critique A1 and B13), from the live objects.
struct LeaveSurfaceReading: Equatable, Sendable {
    var conversation = LeaveConversationParts()
    /// The lens is in a conversation (LensController.conversationActive).
    var lensInConversation = false
    /// LensController.availability is `.available`.
    var lensAvailable = false
    /// LensController.availability is `.dismissed`.
    var lensDismissed = false
    /// LensController.lensBusyReason.
    var lensBusy: String?
    /// LensController.freshCardAge.
    var freshCardAge: Double?
    /// LensController.keepAwakeRunning: the keep-awake repaint runs.
    var keepAwake = false
    /// L14: LensController.restingFrameUp (the resting frame is up on a started display, wanted and not dismissed, with
    /// cards shown).
    var restingUp = false
    /// The glasses' don and hinge reports (WearPolicy: "donned" / "doffed", "open" / "closed", "unknown" until reported).
    var don = "unknown"
    var hinge = "unknown"
    var notificationsAllowed = false
    var appActive = false
}

extension LeaveSurface {
    /// Critique B13: the floor is busy for a card nobody asked for while somebody holds it (hearing, thinking, speaking,
    /// connecting, looking), while a result could not be delivered either (an active response, Aster's held speaking state,
    /// a look, a memo, his speech or its 600 ms grace, no live call), and while a send is about to happen: a create owed, a
    /// phone line on its way, a result delivery running.
    static func floorBusy(voice: VoiceState, resultFloorFree: Bool, createOwed: Bool, phoneLineInFlight: Bool,
                          deliveryRunning: Bool) -> Bool {
        !ConversationFloor.isFree(voice) || !resultFloorFree || createOwed || phoneLineInFlight || deliveryRunning
    }

    /// The surface from AppModel's reading (L12). The conversation's lens is up only in a conversation whose voice state
    /// takes cards, with the lens `.available` (not dismissed, hidden, lost, starting or "Show cards: Off") and not held by
    /// the probe. Worn: not doffed and not folded ("unknown" counts as worn, as everywhere). Donned only when the glasses
    /// say so (critique A1: never "unknown"). The mic is open with keep-awake running only when both hold. A dismissed lens
    /// counts only in a conversation (critique A2). L14: the resting frame takes a card only outside a conversation, while
    /// it is up (a variant never starts the display). When he last spoke, pinched or donned the controller fills in.
    init(reading r: LeaveSurfaceReading) {
        self.init()
        conversationLensUp = r.lensInConversation && LensProactive.takesCards(r.conversation.voice) && r.lensAvailable
            && !r.conversation.heldByProbe
        worn = r.don != "doffed" && r.hinge != "closed"
        donned = r.don == "donned"
        lensAvailable = r.lensAvailable
        lensDismissed = r.lensInConversation && r.lensDismissed
        restingWanted = !r.lensInConversation && r.restingUp
        micOpenKeepAwake = r.conversation.micOpen && r.keepAwake
        floorBusy = r.conversation.floorBusy
        memoRecording = r.conversation.memoRecording
        lensBusy = r.lensBusy
        freshCardAge = r.freshCardAge
        notificationsAllowed = r.notificationsAllowed
        appActive = r.appActive
    }
}

// MARK: - Constants

/// Appendix B with the critique's values. Seconds unless named otherwise. Every one is [HW]-unmeasured.
enum LeaveTiming {
    // Horizon and the active window: leave − 30 min to min(start, leave + 15 min).
    static let lookahead: Double = 4 * 3600
    static let windowBeforeLeave: Double = 30 * 60
    static let windowAfterLeave: Double = 15 * 60
    // Trips (design §6.3): the calendar read, a running event's grace, a leave time in the past, the merge window.
    static let calendarReadBefore: Double = 3600
    static let calendarReadAfter: Double = 12 * 3600
    static let calendarCacheAge: Double = 5 * 60
    static let startedGrace: Double = 10 * 60
    static let leavePastGrace: Double = 15 * 60
    static let mergeWindow: Double = 5 * 60
    // Checks: every 60 s in the active window, 5 min within 2 h of leaving, else 15 min.
    static let checkActive: Double = 60
    static let checkWithinTwoHours: Double = 5 * 60
    static let checkIdle: Double = 15 * 60
    static let twoHours: Double = 2 * 3600
    // Fix: maximum age and accuracy, in the window (or any motion) / outside it.
    static let fixMaxAgeActive: Double = 3 * 60
    static let fixMaxAgeIdle: Double = 15 * 60
    static let fixAccuracyActive: Double = 150
    static let fixAccuracyIdle: Double = 300
    // Cache ages: walk routes, transit (TfL capped by `recommendedMaxAgeMinutes`), status, arrivals from T−12 min.
    static let walkRouteAgeActive: Double = 10 * 60
    static let walkRouteAgeIdle: Double = 15 * 60
    static let transitRouteAgeActive: Double = 3 * 60
    static let transitRouteAgeIdle: Double = 15 * 60
    static let statusAge: Double = 2 * 60
    static let arrivalsAge: Double = 60
    static let platformFrom: Double = 12 * 60
    // Travel choice: transit must beat walking by 3 min; walking stays an option up to 60 min.
    static let transitMustBeat: Double = 3 * 60
    static let walkFallbackMax: Double = 60 * 60
    // Radii in metres (critique B3: underway needs distance − accuracy ≥ 200 m; there needs distance + accuracy ≤ 150 m).
    static let startRegionRadius: Double = 150
    static let underwayMove: Double = 200
    static let thereRadius: Double = 150
    /// Critique B3: riding, driving or running for 2 of the last 3 minutes means underway.
    static let motionMinutesNeeded = 2
    static let motionMinutesWindow = 3
    // Late after the leave time + 3 min; gone at start + 15 min.
    static let lateAfterLeave: Double = 3 * 60
    static let goneAfterStart: Double = 15 * 60
    // Budgets (critique D2): leave lens cards 2 per event and 6 a day; alerts 2 per event and 6 a day. Asked cards are free.
    static let lensCardsPerEvent = 2
    static let lensCardsPerDay = 6
    static let alertsPerEvent = 2
    static let alertsPerDay = 6
    // Follow-ups (critique D1): a change card when the leave time moved 3 min or more earlier; the "Leave now" card
    // (behind "Remind me again") needs 8 min of travel and 90 s since the last card.
    static let changeMinMove: Double = 3 * 60
    static let nowCardMinTravel: Double = 8 * 60
    static let followUpGap: Double = 90
    // Holds (critique A3): a busy floor waits up to 30 s, then the lens; a busy lens up to 60 s, then the phone; a memo
    // goes to the phone at once, silently. While a hold runs the pending alert moves to the hold's end + 5 s.
    static let floorHold: Double = 30
    static let busyLensHold: Double = 60
    static let memoHold: Double = 0
    static let freshCardHold: Double = 15
    static let alertAfterHold: Double = 5
    // Engaged (critique A1): he spoke, pinched or donned within 20 s. A resting card not confirmed within 20 s is not shown;
    // one that went up stays 60 s (L14, the conversation card's fixed life, critique C6), or until Done, Talk or his Back.
    static let engagedWindow: Double = 20
    static let restingConfirm: Double = 20
    static let restingLife: Double = 60
    // Notification: the heads-up alert fires 20 s after the heads-up time, so the lens can claim it; an alert from a fix
    // older than 15 min ends "· from 08:19" (critique B7).
    static let alertGrace: Double = 20
    static let alertFixAgeShown: Double = 15 * 60
    // Voice: a plan older than 3 min is refreshed for an ask, bounded at 3.5 s; the asked card updates in place once
    // when the refresh moves the leave time 2 min or more (critique B11).
    static let voicePlanFresh: Double = 3 * 60
    static let voiceRefreshBound: Double = 3.5
    static let askedUpdateMove: Double = 2 * 60
    // Context line (critique A4): latched; it moves with 2 min of change or a 10 min old check; urgent within 60 min of
    // leaving, where it sits outside the budget and is capped at 48 tokens.
    static let lineHysteresis: Double = 2 * 60
    static let lineMaxCheckedAge: Double = 10 * 60
    static let urgentWithin: Double = 60 * 60
    static let urgentLineMaxTokens = 48
    // Conversation ticks (design §6.2, critique G): a tick when the plan is 5 min old; nothing while connecting, then 3 s
    // after the connection; triggers are debounced 1 s.
    static let conversationPlanAge: Double = 5 * 60
    static let afterConnect: Double = 3
    static let pokeDebounce: Double = 1
    // Fetch rounds (design §6.1): 6 s per request, at most 4 rounds and 8 s in all.
    static let requestTimeout: Double = 6
    static let maxRounds = 4
    static let roundsBudget: Double = 8
    // TfL: 60 s back-off after 429 / 420; the origin rounded to 3 decimals; 4 s (TfL) and 6 s (MapKit) timeouts.
    static let tflBackoff: Double = 60
    static let originDecimals = 3
    static let tflTimeout: Double = 4
    static let mapkitTimeout: Double = 6
    // Places (critique B5): a search result needs a token overlap of 0.5 and must lie within 10 km of the fix or the
    // campus; nothing farther than 30 km is ever kept; the cache keeps 200 places for 30 days.
    static let placeSearchRadius: Double = 10_000
    static let placeSanityRadius: Double = 30_000
    static let placeTokenOverlap = 0.5
    static let placeCacheDays = 30
    static let placeCacheMax = 200
}
