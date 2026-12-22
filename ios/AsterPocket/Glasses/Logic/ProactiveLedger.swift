// Wave 2 shared (built once by leave-now L5; docs/wave2/leave-now-design.md critique D2, brief-design.md critique A7,
// meeting-brief-design.md M5, cloud-bridge-design.md §1.6): the one daily budget for unprompted lens cards.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Leave-now is wave-2 feature 1, so it builds the ledger with
// the superset API; the morning brief, the meeting brief and the cloud bridge only add entries (a kind and its rules),
// never a second ledger (one canonical path: Glasses/Logic).
//
// - `admit(kind:at:timeCritical:)` says whether a card of that kind may go up now: 8 unprompted cards a day in all, the
//   last 2 only for time-critical leave cards; a brief needs 10 min from any other proactive card; job cards that answer
//   his own asks are never counted or spaced.
// - `record(kind:at:)` is called only after the card was really sent (a refused or failed card costs nothing).
// - `byPriority` orders kinds that are due together: leave, then job, then meeting, then morning.
// - Days are local and reset at midnight. Persisted in UserDefaults (`aster.proactive.ledger.v1`): counts and times only.
//
// Nothing here is hardware-verified.

import Foundation

/// Who wants to put an unprompted card on the lens, highest priority first.
enum ProactiveKind: String, Codable, CaseIterable, Comparable, Sendable {
    /// Leave-now's heads-up and follow-up cards (time-critical: they may use the last two slots).
    case leave
    /// A cloud-bridge job card that answers his own ask (cloud-bridge-design.md §1.6): never counted, never spaced. A job
    /// card that does not answer an ask he just made (the deferred idle:job card, phase-2 watchers) is a new kind.
    case job
    /// The meeting brief (meeting-brief-design.md M5).
    case meeting
    /// The morning brief (brief-design.md critique A7).
    case morning

    /// Lower goes first when two are due together.
    var priority: Int {
        switch self {
        case .leave: return 0
        case .job: return 1
        case .meeting: return 2
        case .morning: return 3
        }
    }

    static func < (a: ProactiveKind, b: ProactiveKind) -> Bool { a.priority < b.priority }

    /// Counted in the daily cap: every kind except job cards that answer his own asks. A later kind is counted unless it
    /// says otherwise.
    var counted: Bool { self != .job }

    /// Needs `ProactiveLedger.spacing` from any other proactive card: the briefs (brief critique A7, meeting-brief M5).
    var spaced: Bool { self == .meeting || self == .morning }

    /// May use the slots kept for time-critical cards: only leave cards, and only when time-critical.
    var mayUseReserve: Bool { self == .leave }
}

struct ProactiveLedger: Codable, Equatable, Sendable {
    static let defaultsKey = "aster.proactive.ledger.v1"
    /// Unprompted lens cards a day across every kind (critique D2; founder question LN-6).
    static let dailyCap = 8
    /// The last slots of the cap, kept for time-critical leave cards.
    static let timeCriticalReserve = 2
    /// A brief needs this long after any other proactive card.
    static let spacing: TimeInterval = 10 * 60

    enum Refusal: String, Equatable, Sendable {
        case cap
        case spacing
    }

    enum Admission: Equatable, Sendable {
        case admitted
        case refused(Refusal)
    }

    /// The local day ("2026-10-26") the counts belong to.
    private(set) var day: String?
    /// Counted cards on `day`, by kind (raw values, so a blob from a build with other kinds still decodes).
    private(set) var counts: [String: Int] = [:]
    /// When each kind last put a card up (counted or not): the briefs' spacing reads the latest of them.
    private(set) var lastAt: [String: Date] = [:]
    /// The phone's zone: days are local and reset at midnight. Not persisted.
    var zone: TimeZone = .current

    private enum CodingKeys: String, CodingKey {
        case day, counts, lastAt
    }

    init(zone: TimeZone = .current) {
        self.zone = zone
    }

    private func today(_ now: Date) -> String { LocalDay.of(now, in: zone).iso }

    /// Counted cards on the local day of `now`.
    func used(at now: Date) -> Int {
        day == today(now) ? counts.values.reduce(0, +) : 0
    }

    /// Counted cards of one kind on the local day of `now`.
    func count(_ kind: ProactiveKind, at now: Date) -> Int {
        day == today(now) ? counts[kind.rawValue, default: 0] : 0
    }

    /// The last proactive card of any kind (counted or not).
    var lastCardAt: Date? { lastAt.values.max() }

    /// May a card of `kind` go up at `now`? The cap is checked before the spacing.
    func admit(kind: ProactiveKind, at now: Date, timeCritical: Bool = false) -> Admission {
        guard kind.counted else { return .admitted }
        let limit = timeCritical && kind.mayUseReserve ? Self.dailyCap : Self.dailyCap - Self.timeCriticalReserve
        if used(at: now) >= limit { return .refused(.cap) }
        if kind.spaced, let last = lastCardAt, now.timeIntervalSince(last) < Self.spacing { return .refused(.spacing) }
        return .admitted
    }

    /// A card of `kind` went up at `now` (call only after a good send).
    mutating func record(kind: ProactiveKind, at now: Date) {
        let d = today(now)
        if day != d {
            day = d
            counts = [:]
        }
        if kind.counted { counts[kind.rawValue, default: 0] += 1 }
        lastAt[kind.rawValue] = max(lastAt[kind.rawValue] ?? now, now)
    }

    /// Kinds due together, in the order they may go up.
    static func byPriority(_ kinds: [ProactiveKind]) -> [ProactiveKind] {
        kinds.enumerated().sorted { a, b in
            a.element.priority != b.element.priority ? a.element.priority < b.element.priority : a.offset < b.offset
        }.map(\.element)
    }

    // MARK: Persistence (counts and times only)

    static func load(from defaults: UserDefaults, zone: TimeZone = .current) -> ProactiveLedger {
        guard let data = defaults.data(forKey: defaultsKey),
              var ledger = try? JSONDecoder().decode(ProactiveLedger.self, from: data) else { return ProactiveLedger(zone: zone) }
        ledger.zone = zone
        return ledger
    }

    func save(to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
