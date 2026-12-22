// Wave 2 capture (C4): reading the photo (docs/wave2/capture-design.md §4.1-§4.3, with its Critique M10, M16 and m20 and
// the build plan's corrections).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Nothing here talks to a server: C8 sends these bodies (the
// import route through `AsterAPI.memoryImport`, the capture route through C11's client) and hands the answers here.
//
// - `CaptureRequestBuilder`: the live import route's body is M5's own (`ImportRequestBuilder.body`): origin glasses, one
//   image part, no hint, no notes and no schedules (nothing from memory is sent). The capture route's body (after the
//   deploy) is its exact allowlist: job, timezone, at, want, image. There is no probe body (M16).
// - `CaptureResponseParser`: the capture route's answer (design §4.3), strict and bounded: an item with an impossible
//   date, a bad time, an unknown kind, weekday or relative word, or no title is dropped; at most 5 items; unknown keys
//   are ignored; a bad full-date guess is dropped but the item kept (the guess is only a cross-check).
// - `CaptureImportMapping`: the live M5 answer as capture items (design §4.2 as the Critique cut it):
//   - a dated entry is one event per date, its place kept; a time the reader did not see printed is marked; the year
//     counts as printed only when the entry's evidence shows it (else the no-year rule applies);
//   - at most 5 events in all, entries and plan facts together: the dates from the request's day on, soonest first, so
//     a series' past dates never push the coming ones out; with none to come, the latest past ones ("That date has
//     passed");
//   - the two readers' own versions of one event (agreement first and second, the same date or weekday, title Jaccard
//     >= 0.5) are one event with the fields that differ marked, and alternatives mark too (M10);
//   - a plan fact with a date that no entry covers is a date-only event, marked (M10 cut the time and deadline
//     heuristics);
//   - one weekday-only entry on a document that is not a timetable is its next occurrence (the resolver marks it
//     weekday_only; the plan's issue 6); a timetable document, a schedule of classes, shifts or sport, or two or more
//     weekly entries is "That's a timetable" (m20);
//   - nothing read on an unreadable photo is unreadable; nothing dated is "No date found", except that a reminder takes
//     the document's title, undated.
// - `CaptureReadRouting` (M16, no probe): the capture route only while the session pins capture_event (the server has
//   it) and Developer › Capture reader is Auto. A 403 or 404 from it means this server has none: the import route now if
//   10 s of the run remain, and for the next 30 min. 429, 5xx, a timeout or a refused body: the import route once if 10 s
//   remain. A failed import read, or a phone that must pair again, is the problem card (Retry; no automatic retry:
//   speed).
// Every value here is a design value [M]; nothing here logs or is hardware-verified.

import Foundation

// MARK: - Routes

/// Which server route reads the photo: the capture route (after the deploy) or the live M5 import route.
enum CaptureReadRoute: String, Equatable, Sendable, CaseIterable {
    case capture
    case `import`
}

/// Developer › "Capture reader" (the setting lands with C5): Auto, or the import route only (A/B and rollback).
enum CaptureReaderRoute: String, Codable, Sendable, CaseIterable {
    case auto, importOnly

    var title: String {
        switch self {
        case .auto: return "Auto"
        case .importOnly: return "Import route only"
        }
    }
}

// MARK: - The read

struct CaptureReadResult: Equatable, Sendable {
    var route: CaptureReadRoute
    /// ok, partial or unreadable.
    var quality: String
    /// What the photo shows (the capture route's kinds; the import route's kind_guess): a log code.
    var docKind: String
    /// At most 5 items, to resolve (`CaptureDateResolver`).
    var events: [CaptureRawEvent]
    /// Further dated items the reader saw (capture route), or the dated items the import mapping left out (past dates
    /// while some are to come, and any past the 5): a log count.
    var more: Int
    var readerModel: String?
    var readerMs: Int?
    /// unreadable, timetable or noDate; nil when there are items to resolve.
    var problem: CaptureProblem?
    /// Import route: what the items came from ("entries", "facts", "title"; "" for none), a log code.
    var mappedFrom: String
}

// MARK: - Request bodies

enum CaptureRequestBuilder {
    /// The live import route (`POST /api/device/memory/import`): M5's exact body, origin glasses, one image, no hint,
    /// notes or schedules.
    static func importBody(imageBase64: String, mime: String = "image/jpeg", jobId: UUID, timezone: String,
                           at: Date) -> [String: JSONValue] {
        let context = ImportRequestContext(jobId: jobId, origin: ImportOrigin.glasses, timezone: timezone, at: at,
                                           hintTimetable: false)
        return ImportRequestBuilder.body(parts: [.image(base64: imageBase64, mime: mime)], context: context, scheduleWire: [])
    }

    /// The capture route (`POST /api/device/capture/read`, after the deploy): job, timezone, at, want, image.
    static func captureBody(imageBase64: String, mime: String = "image/jpeg", jobId: UUID, timezone: String, at: Date,
                            want: CaptureWant) -> [String: JSONValue] {
        [
            "job": .string(jobId.uuidString.lowercased()),
            "timezone": .string(timezone),
            "at": .string(ImportRequestBuilder.isoLocal(at, timezone: timezone)),
            "want": .string(want.rawValue),
            "image": ["mime": .string(mime), "data": .string(imageBase64)],
        ]
    }
}

// MARK: - The capture route's answer (design §4.3)

enum CaptureResponseParser {
    static let maxEvents = 5
    static let maxMore = 50
    static let docKinds: Set<String> = ["poster", "flyer", "letter", "ticket", "invitation", "whiteboard", "screen", "sign",
                                        "receipt", "other"]
    static let qualities: Set<String> = ["ok", "partial", "unreadable"]
    /// Titles and places are bounded here and cut at a word to 60 by `CaptureText`; evidence is 60.
    static let textBound = 200
    static let evidenceCap = 60
    static let modelCap = 40
    /// Years outside this are a broken answer.
    static let years = 1900...2200

    /// nil = not a capture answer.
    static func parse(_ json: JSONValue) -> CaptureReadResult? {
        guard let document = json["document"]?.objectValue, let rows = json["events"]?.arrayValue else { return nil }
        let quality = document["quality"]?.stringValue.flatMap { qualities.contains($0) ? $0 : nil } ?? "partial"
        let kind = document["kind"]?.stringValue.flatMap { docKinds.contains($0) ? $0 : nil } ?? "other"
        var events: [CaptureRawEvent] = []
        for row in rows where events.count < maxEvents {
            if let event = parseEvent(row) { events.append(event) }
        }
        let reader = json["reader"]?.objectValue
        return CaptureReadResult(
            route: .capture, quality: quality, docKind: kind, events: events,
            more: min(maxMore, max(0, json["more"]?.intValue ?? 0)),
            readerModel: reader?["model"]?.stringValue.map { String($0.prefix(modelCap)) },
            readerMs: reader?["ms"]?.intValue.flatMap { $0 >= 0 ? $0 : nil },
            problem: events.isEmpty ? (quality == "unreadable" ? .unreadable : .noDate) : nil, mappedFrom: "")
    }

    /// One item; nil when any field breaks the contract (the item is dropped, never guessed).
    static func parseEvent(_ row: JSONValue) -> CaptureRawEvent? {
        guard case .object(let o) = row, let title = text(o["title"], bound: textBound) else { return nil }
        let kind: CaptureKind
        switch o["kind"] {
        case nil, .null?: kind = .event
        case .string(let raw)?:
            guard let known = CaptureKind(rawValue: raw) else { return nil }
            kind = known
        default: return nil
        }
        guard let date = printedDate(o["date"]), let start = hhmm(o["start"], endOfDay: false),
              let end = hhmm(o["end"], endOfDay: true) else { return nil }
        return CaptureRawEvent(
            title: title, kind: kind, date: date,
            iso: o["iso"]?.stringValue.flatMap { LocalDay(iso: $0) != nil ? $0 : nil },
            start: start, end: end, allDay: o["all_day"]?.boolValue ?? false, place: text(o["place"], bound: textBound),
            evidence: text(o["evidence"], bound: evidenceCap),
            confidence: o["confidence"]?.stringValue.flatMap(CaptureConfidence.init(rawValue:)) ?? .low)
    }

    /// The printed parts; absent or null = nothing printed. nil = a part out of range, an impossible date (31 Feb in any
    /// year, 29 Feb in a given non-leap year) or an unknown relative word.
    static func printedDate(_ value: JSONValue?) -> CapturePrintedDate? {
        switch value {
        case nil, .null?:
            return CapturePrintedDate()
        case .object(let d)?:
            guard let year = number(d["y"], years), let month = number(d["m"], 1...12), let day = number(d["d"], 1...31),
                  let weekday = number(d["wd"], 1...7) else { return nil }
            var relative: String?
            switch d["rel"] {
            case nil, .null?: relative = nil
            case .string(let raw)?:
                let word = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard CaptureDateResolver.relativeWords.contains(word) else { return nil }
                relative = word
            default: return nil
            }
            if let month, let day {
                // No year: a date some year has (29 Feb is fine; 2028 is a leap year).
                guard day <= LocalDay.daysIn(month: month, year: year ?? 2028) else { return nil }
            }
            return CapturePrintedDate(year: year, month: month, day: day, weekday: weekday, relative: relative)
        default:
            return nil
        }
    }

    /// Absent or null -> .some(nil); an integer in `range` -> .some(value); anything else -> nil.
    private static func number(_ value: JSONValue?, _ range: ClosedRange<Int>) -> Int?? {
        switch value {
        case nil, .null?: return .some(nil)
        case let v?:
            guard let n = v.intValue, range.contains(n) else { return nil }
            return .some(n)
        }
    }

    private static let clock = try! NSRegularExpression(pattern: #"^\d{1,2}:\d{2}$"#)

    /// "HH:MM" 24 h ("24:00" only as an end). Absent or null -> .some(nil); malformed -> nil.
    private static func hhmm(_ value: JSONValue?, endOfDay: Bool) -> String?? {
        switch value {
        case nil, .null?: return .some(nil)
        case .string(let raw)?:
            let ns = raw as NSString
            guard clock.firstMatch(in: raw, range: NSRange(location: 0, length: ns.length)) != nil,
                  (endOfDay ? ImportTime.minutes(raw) : ScheduleClock.minutes(raw)) != nil else { return nil }
            return .some(raw)
        default: return nil
        }
    }

    /// Trimmed and bounded; nil when empty or not text.
    private static func text(_ value: JSONValue?, bound: Int) -> String? {
        guard let raw = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return String(raw.prefix(bound)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - The live import route, mapped (design §4.2; Critique M10, m20)

enum CaptureImportMapping {
    static let maxEvents = 5
    /// The two readers' versions of one event: titles at least this alike.
    static let mergeTitleJaccard = 0.5
    /// Schedules of these kinds are timetables.
    static let timetableKinds: Set<ScheduleKind> = [.classes, .work, .sport]

    /// One entry as the mapping sees it: the entry, its doubts, its place (filled from the other reader).
    private struct Item {
        var entry: ImportReadEntry
        var hedges: Set<CaptureHedge>
        var place: String?
    }

    /// One dated item before the cap: the event, its day (a weekday-only entry: its next occurrence from the request's
    /// day), whether an entry gave it, and the reading order.
    private struct Candidate {
        var event: CaptureRawEvent
        var day: LocalDay
        var fromEntry: Bool
        var order: Int
    }

    /// `today` is the request's local day (C8: `CaptureClock.wall(now, zone:).day`); the 5 kept are the dates from it on.
    static func result(from read: ImportReadResult, want: CaptureWant, today: LocalDay) -> CaptureReadResult {
        let document = read.document
        func done(_ events: [CaptureRawEvent], more: Int = 0, problem: CaptureProblem?, from: String) -> CaptureReadResult {
            CaptureReadResult(route: .import, quality: document.quality, docKind: document.kindGuess ?? "other",
                              events: events, more: more, readerModel: nil, readerMs: nil, problem: problem,
                              mappedFrom: from)
        }
        let items = merged(read.schedule?.entries ?? [])
        let datedFacts = read.facts.filter { $0.kind == "plan" && LocalDay(iso: $0.when) != nil }
        if items.isEmpty, datedFacts.isEmpty, document.quality == "unreadable" { return done([], problem: .unreadable, from: "") }
        // m20: a weekly grid is a timetable; one class added from it would be the wrong result.
        let weekly = items.filter { ($0.entry.dates ?? []).isEmpty && $0.entry.weekday != nil }
        if document.kindGuess == "timetable" || read.schedule.map({ timetableKinds.contains($0.kind) }) == true
            || weekly.count >= 2 {
            return done([], problem: .timetable, from: "")
        }

        var candidates: [Candidate] = []
        var covered = Set<String>()
        for item in items {
            let entry = item.entry
            let hedges = CaptureHedge.ordered(item.hedges)
            func add(_ date: CapturePrintedDate, iso: String?, day: LocalDay, extra: [CaptureHedge] = []) {
                let event = CaptureRawEvent(title: entry.title, kind: .event, date: date, iso: iso, start: entry.start,
                                            end: entry.end, allDay: false, place: item.place, evidence: entry.evidence,
                                            confidence: .high, hedges: CaptureHedge.ordered(hedges + extra))
                candidates.append(Candidate(event: event, day: day, fromEntry: true, order: candidates.count))
            }
            if let dates = entry.dates, !dates.isEmpty {
                for iso in dates {
                    guard let day = LocalDay(iso: iso) else { continue }
                    add(printed(iso: iso, evidence: entry.evidence), iso: iso, day: day)
                    covered.insert(iso)
                }
            } else if let weekday = entry.weekday {
                // A single weekly entry (two or more are a timetable): its next occurrence.
                add(CapturePrintedDate(weekday: weekday), iso: nil,
                    day: today.adding(days: ((weekday - today.isoWeekday) % 7 + 7) % 7))
            } else if let range = entry.dateRanges?.first, let day = LocalDay(iso: range.from) {
                // A printed date range: its first day, marked when it spans several.
                add(printed(iso: range.from, evidence: entry.evidence), iso: range.from, day: day,
                    extra: range.from == range.to ? [] : [.dateUnclear])
                covered.insert(range.from)
            }
        }
        for fact in datedFacts {
            guard let iso = fact.when, let day = LocalDay(iso: iso), !covered.contains(iso) else { continue }
            covered.insert(iso)
            // Date only, marked (M10).
            let event = CaptureRawEvent(title: fact.text, kind: .event, date: printed(iso: iso, evidence: fact.evidence),
                                        iso: iso, start: nil, end: nil, allDay: true, place: nil, evidence: fact.evidence,
                                        confidence: .high, hedges: [.dateUnclear])
            candidates.append(Candidate(event: event, day: day, fromEntry: false, order: candidates.count))
        }
        // The cap keeps what is still to come, soonest first; with nothing to come, the latest past dates.
        let coming = candidates.filter { $0.day >= today }.sorted { a, b in
            if a.day != b.day { return a.day < b.day }
            if a.event.start != b.event.start { return (a.event.start ?? "") < (b.event.start ?? "") }
            return a.order < b.order
        }
        let kept = coming.isEmpty
            ? Array(candidates.sorted { $0.day != $1.day ? $0.day > $1.day : $0.order < $1.order }.prefix(maxEvents))
            : Array(coming.prefix(maxEvents))
        if !kept.isEmpty {
            return done(kept.map(\.event), more: candidates.count - kept.count, problem: nil,
                        from: kept.contains(where: \.fromEntry) ? "entries" : "facts")
        }
        if document.quality == "unreadable" { return done([], problem: .unreadable, from: "") }
        // Nothing dated: a reminder takes the document's title, undated.
        if want == .reminder, let title = document.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return done([CaptureRawEvent(title: title, kind: .task)], problem: nil, from: "title")
        }
        return done([], problem: .noDate, from: "")
    }

    /// The printed parts of an ISO date: the year only when the evidence shows it.
    static func printed(iso: String, evidence: String?) -> CapturePrintedDate {
        guard let day = LocalDay(iso: iso) else { return CapturePrintedDate() }
        let numbers = (evidence ?? "").split { !$0.isNumber }.map(String.init)
        return CapturePrintedDate(year: numbers.contains(String(day.year)) ? day.year : nil, month: day.month, day: day.day)
    }

    /// M10: a "first" entry and a "second" entry for the same date (or weekday) with titles alike are one event: the
    /// first reader's values, the fields that differ marked, a missing place filled. Entries the readers matched carry
    /// their disagreement as alternatives, which mark too.
    private static func merged(_ entries: [ImportReadEntry]) -> [Item] {
        var partner: [Int: Int] = [:]
        var paired = Set<Int>()
        for i in entries.indices where entries[i].agreement == .first {
            let match = entries.indices.first { j in
                !paired.contains(j) && entries[j].agreement == .second && sameSlot(entries[i], entries[j])
                    && CaptureText.titleJaccard(entries[i].title, entries[j].title) >= mergeTitleJaccard
            }
            if let j = match {
                partner[i] = j
                paired.insert(j)
            }
        }
        return entries.indices.compactMap { i -> Item? in
            guard !paired.contains(i) else { return nil }
            let entry = entries[i]
            var hedges = Set<CaptureHedge>()
            if !entry.timePrinted { hedges.insert(.timeUnclear) }
            for alternative in entry.alternatives ?? [] {
                if let title = alternative.title, !sameText(title, entry.title) { hedges.insert(.titleUnclear) }
                if let place = alternative.location, !sameText(place, entry.location) { hedges.insert(.placeUnclear) }
            }
            var place = entry.location
            if let j = partner[i] {
                let other = entries[j]
                if other.start != entry.start || other.end != entry.end || !other.timePrinted { hedges.insert(.timeUnclear) }
                if !sameText(other.title, entry.title) { hedges.insert(.titleUnclear) }
                if let mine = entry.location, let theirs = other.location, !sameText(mine, theirs) {
                    hedges.insert(.placeUnclear)
                }
                place = place ?? other.location
            }
            return Item(entry: entry, hedges: hedges, place: place)
        }
    }

    private static func sameSlot(_ a: ImportReadEntry, _ b: ImportReadEntry) -> Bool {
        let da = Set(a.dates ?? [])
        let db = Set(b.dates ?? [])
        if !da.isEmpty || !db.isEmpty { return !da.isDisjoint(with: db) }
        guard let wa = a.weekday else { return false }
        return wa == b.weekday
    }

    /// The server's `_import_same_text`: case-folded, whitespace collapsed.
    private static func sameText(_ a: String?, _ b: String?) -> Bool {
        func norm(_ s: String?) -> String { (s ?? "").lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        return norm(a) == norm(b)
    }
}

// MARK: - Route choice (Critique M16: no probe)

/// A failed read: the HTTP status (0 for a transport error or a timeout), the server's code, and whether the phone must
/// pair again (`AsterAPIError.requiresRepair`).
struct CaptureReadFailure: Equatable, Sendable {
    var status: Int
    var code: String
    var requiresRepair = false
}

enum CaptureReadStep: Equatable, Sendable {
    /// Read the same photo on the import route now (once).
    case importNow
    /// The problem card (Retry · Done).
    case problem(CaptureProblem)
}

struct CaptureReadFallback: Equatable, Sendable {
    var step: CaptureReadStep
    /// This server has no capture route: the import route until this time.
    var missingUntil: Double?
}

enum CaptureReadRouting {
    /// The tool the server pins in the same deploy as the capture route (`SessionToolCatalog.shared.current`).
    static let toolName = "capture_event"
    /// A 403 / 404 from the capture route: the import route for this long (a deploy mid-run is picked up after it).
    static let missingMemory: Double = 1_800
    /// Falling back to the import route needs this much of the run left.
    static let fallbackMinSeconds: Double = 10

    /// The session's tools pin capture_event.
    static func capturePinned(_ tools: [JSONValue]) -> Bool {
        tools.contains { $0["name"]?.stringValue == toolName }
    }

    /// The route for a new read.
    static func first(capturePinned: Bool, reader: CaptureReaderRoute, missingUntil: Double?,
                      now: Double) -> CaptureReadRoute {
        guard reader == .auto, capturePinned else { return .import }
        if let until = missingUntil, now < until { return .import }
        return .capture
    }

    /// What follows a failed read with `remaining` seconds of the run left.
    static func afterFailure(_ route: CaptureReadRoute, _ failure: CaptureReadFailure, remaining: Double,
                             now: Double) -> CaptureReadFallback {
        let failed = CaptureReadFallback(step: .problem(.readFailed), missingUntil: nil)
        // The import route is the last one; a phone that must pair again can't read anywhere.
        guard route == .capture, !failure.requiresRepair, failure.status != 401 else { return failed }
        let missing = failure.status == 403 || failure.status == 404
        return CaptureReadFallback(step: remaining >= fallbackMinSeconds ? .importNow : .problem(.readFailed),
                                   missingUntil: missing ? now + missingMemory : nil)
    }

    /// Each route's deadline (the import client allows 75 s; the run cancels it at 25 s).
    static func deadline(_ route: CaptureReadRoute) -> Double {
        route == .capture ? CaptureTiming.captureRouteDeadline : CaptureTiming.importRouteDeadline
    }
}
