// Patch M5 read request and response (docs/memory-import-m5/SPEC.md rev 2 §4.1, §4.4). Owner P5. Pure (Foundation),
// compiled into AsterPocketTests.
//
// Request `POST /api/device/memory/import` (exact allowlist): job, origin, timezone, at, parts, hint, notes, schedules.
// - Images <= 6 per request; one PDF (<= 6 MB raw, <= 20 pages) per request; the rest of a split job goes in further
//   requests of the SAME job. Text <= 40,000 characters in total. The body stays under 8 MB.
// - `text` parts, `notes` and schedule titles are MASKED here (`MemorySealer.maskImported` / `maskedText`): a sealed
//   value (a student number) never leaves the phone in them. Images and PDFs cannot be masked (SPEC §7).
// - The accurate OCR text is never part of a request (SPEC §3.5 step 5).
// Response: the readable keys the server expands (`document`, `facts`, `schedule`, `readers`), parsed with bounds.
// Nothing here logs text, titles or URLs.

import Foundation

// MARK: - Request

/// One prepared part. Images and PDFs carry their base64 string (never decoded again on the phone).
struct ImportRequestPart: Equatable, Sendable {
    enum Kind: String, Sendable { case image, pdf, text }
    var kind: Kind
    var mime: String?
    var base64: String?
    var pages: Int?
    /// Already masked by the builder when the part is added through `textPart`.
    var text: String?
    var title: String?

    static func image(base64: String, mime: String = "image/jpeg") -> ImportRequestPart {
        ImportRequestPart(kind: .image, mime: mime, base64: base64)
    }

    static func pdf(base64: String, pages: Int) -> ImportRequestPart {
        ImportRequestPart(kind: .pdf, mime: "application/pdf", base64: base64, pages: pages)
    }

    /// A text part, masked with the imported-text sealer (the only way a text part is built).
    static func textPart(_ text: String, title: String?) -> ImportRequestPart {
        ImportRequestPart(kind: .text, text: ImportWireText.body(MemorySealer.maskImported(text)),
                          title: title.map { ImportWireText.line(MemorySealer.maskImported($0), limit: 200) }.flatMap { $0.isEmpty ? nil : $0 })
    }
}

/// An existing schedule the reader may say this document replaces (`schedules[].ref`).
struct ImportScheduleRef: Equatable, Sendable {
    let ref: String
    let setId: UUID
}

struct ImportRequestContext: Sendable {
    var jobId: UUID
    var origin: String
    var timezone: String
    var at: Date
    var hintTimetable: Bool
    /// Live notes (masked, newest first, at most 60).
    var notes: [String] = []
    /// Active sets with their entry titles.
    var schedules: [(set: ScheduleSet, titles: [String])] = []
}

enum ImportRequestBuilder {
    static let maxImagesPerRequest = 6
    static let maxTextChars = 40_000
    /// The server's `IMPORT_MAX_TEXT_PARTS`.
    static let maxTextParts = 8
    static let maxNotes = 60
    static let noteChars = 300
    static let maxScheduleTitles = 20
    static let maxBodyBytes = 8 * 1024 * 1024
    /// base64 bytes of image/PDF data per request (the rest of the 8 MB is JSON, text and notes).
    static let dataBudgetBytes = 7 * 1024 * 1024
    /// Step 6 (P4's size clash): a raw PDF goes as one part only up to 5.9 MB. Its base64 (4/3) plus the JSON around it
    /// must stay under the server's 8 MiB body cap (`MAX_MEMORY_IMPORT_BODY_BYTES`); 6 MiB raw is exactly 8 MiB of
    /// base64 and would get 413. Larger PDFs go as page renders + the text layer.
    static let pdfRawMaxBytes = 5_900_000
    static let pdfMaxPages = 20
    /// Origins the server accepts (`ical` is parsed on the phone and never sent).
    static let wireOrigins: Set<String> = [ImportOrigin.share, ImportOrigin.photos, ImportOrigin.files, ImportOrigin.paste,
                                           ImportOrigin.glasses, ImportOrigin.web]

    /// A raw PDF goes as one `pdf` part only when it is <= 6 MB and <= 20 pages (SPEC §4.3).
    static func pdfFitsAsOnePart(rawBytes: Int, pages: Int) -> Bool {
        rawBytes <= pdfRawMaxBytes && pages >= 1 && pages <= pdfMaxPages
    }

    /// Masked note texts for `notes` (<= 60, <= 300 characters each). Sealed spans never leave.
    static func notes(from records: [MemoryRecord]) -> [String] {
        records.sorted { $0.createdAt > $1.createdAt }.lazy.map { ImportWireText.line($0.maskedText, limit: noteChars) }
            .filter { !$0.isEmpty }.prefix(maxNotes).map { $0 }
    }

    /// Splits the parts into the requests of ONE job: images in groups of <= 6 within the data budget, a PDF alone,
    /// text parts (<= 40,000 characters together, counted in Unicode scalars like the server's `len`, and at most 8
    /// parts: the overflow is joined into the 8th) with the first request.
    static func batches(_ parts: [ImportRequestPart]) -> [[ImportRequestPart]] {
        var texts: [ImportRequestPart] = []
        var left = maxTextChars
        for part in parts where part.kind == .text {
            guard left > 0, let raw = part.text else { continue }
            let text = ImportWireText.body(raw)
            guard !text.unicodeScalars.isEmpty, text.contains(where: { !$0.isWhitespace }) else { continue }
            var p = part
            if texts.count == maxTextParts, var last = texts.popLast() {
                // Review fix: the server takes at most 8 text parts per request; later parts join the 8th.
                let joined = ImportWireText.prefixScalars("\n\n" + text, left)
                last.text = (last.text ?? "") + joined
                left -= joined.unicodeScalars.count
                texts.append(last)
                continue
            }
            p.text = ImportWireText.prefixScalars(text, left)
            left -= p.text?.unicodeScalars.count ?? 0
            texts.append(p)
        }
        var out: [[ImportRequestPart]] = []
        for part in parts where part.kind == .pdf { out.append([part]) }
        var group: [ImportRequestPart] = []
        var bytes = 0
        for part in parts where part.kind == .image {
            let size = part.base64?.utf8.count ?? 0
            if !group.isEmpty, group.count >= maxImagesPerRequest || bytes + size > dataBudgetBytes {
                out.append(group)
                group = []
                bytes = 0
            }
            group.append(part)
            bytes += size
        }
        if !group.isEmpty { out.append(group) }
        if out.isEmpty {
            if !texts.isEmpty { out.append(texts) }
        } else {
            out[0].append(contentsOf: texts)
        }
        return out
    }

    /// The `schedules` refs (s1, s2, …) for the active sets, titles masked.
    static func scheduleRefs(_ schedules: [(set: ScheduleSet, titles: [String])]) -> (wire: [JSONValue], refs: [ImportScheduleRef]) {
        var wire: [JSONValue] = []
        var refs: [ImportScheduleRef] = []
        for (index, item) in schedules.enumerated() {
            let ref = "s\(index + 1)"
            refs.append(ImportScheduleRef(ref: ref, setId: item.set.id))
            // Review fixes: the server needs every key (null dates included), single-line labels and titles (an iCal
            // SUMMARY can hold "\n") and counts characters as code points.
            let label = ImportWireText.line(MemorySealer.maskImported(item.set.label), limit: 80)
            let titles = Set(item.titles.map { ImportWireText.line(MemorySealer.maskImported($0), limit: 80) }.filter { !$0.isEmpty })
            let weekdays = Array(Set(item.set.weekdayCoverage.filter { (1...7).contains($0) })).sorted()
            let kind: ScheduleKind = item.set.kind == .unknown ? .other : item.set.kind
            let object: [String: JSONValue] = [
                "ref": .string(ref), "label": .string(label.isEmpty ? "Timetable" : label),
                "kind": .string(kind.rawValue),
                "weekdays": .array(weekdays.map { .int($0) }),
                "titles": .array(titles.sorted().prefix(maxScheduleTitles).map { .string($0) }),
                "valid_from": item.set.validFrom.flatMap { ImportDates.parse($0) != nil ? JSONValue.string($0) : nil } ?? .null,
                "valid_to": item.set.validTo.flatMap { ImportDates.parse($0) != nil ? JSONValue.string($0) : nil } ?? .null,
            ]
            wire.append(.object(object))
        }
        return (wire, refs)
    }

    /// One request body (exact allowlist).
    static func body(parts: [ImportRequestPart], context: ImportRequestContext, scheduleWire: [JSONValue]) -> [String: JSONValue] {
        let wireParts: [JSONValue] = parts.map { part in
            var o: [String: JSONValue] = ["type": .string(part.kind.rawValue)]
            switch part.kind {
            case .image, .pdf:
                o["mime"] = .string(part.mime ?? (part.kind == .pdf ? "application/pdf" : "image/jpeg"))
                o["data"] = .string(part.base64 ?? "")
                if part.kind == .pdf, let pages = part.pages { o["pages"] = .int(pages) }
            case .text:
                o["text"] = .string(part.text ?? "")
                if let title = part.title, !title.isEmpty { o["title"] = .string(title) }
            }
            return .object(o)
        }
        return [
            "job": .string(context.jobId.uuidString.lowercased()),
            "origin": .string(wireOrigins.contains(context.origin) ? context.origin : ImportOrigin.files),
            "timezone": .string(context.timezone),
            "at": .string(isoLocal(context.at, timezone: context.timezone)),
            "parts": .array(wireParts),
            "hint": context.hintTimetable ? .string("timetable") : .null,
            "notes": .array(context.notes.map { ImportWireText.line($0, limit: noteChars) }.filter { !$0.isEmpty }
                .prefix(maxNotes).map { .string($0) }),
            "schedules": .array(scheduleWire),
        ]
    }

    /// "2026-10-02T13:05:00+01:00" in the request's zone.
    static func isoLocal(_ date: Date, timezone: String) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(identifier: timezone) ?? .current
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }
}

// MARK: - Response

struct ImportReadDocument: Equatable, Sendable {
    var title: String?
    var kindGuess: String?
    var summary: String?
    /// "ok" | "partial" | "unreadable"
    var quality: String
    var language: String?
}

struct ImportReadFact: Equatable, Sendable {
    var text: String
    /// "fact" | "preference" | "place" | "plan"
    var kind: String
    var person: String?
    var when: String?
    var evidence: String?
    var replacesText: String?
}

struct ImportReadAlternative: Equatable, Sendable {
    var title: String?
    var location: String?
}

struct ImportReadEntry: Equatable, Sendable {
    var weekday: Int?
    var start: String
    var end: String
    var title: String
    var shortTitle: String?
    var kind: String?
    var location: String?
    var group: String?
    /// Normalised weeks text from the server ("1-5,7-11"), or nil = every week.
    var weeks: String?
    var cycleSlot: Int?
    var dateRanges: [DateRange]?
    var dates: [String]?
    var timePrinted: Bool
    var evidence: String?
    var agreement: EntryAgreement
    var alternatives: [ImportReadAlternative]?
    var notes: String?
    /// The printed weeks text (`weeks_text`), verbatim.
    var weeksText: String? = nil
    /// The server's `check` ("weeks"), or "cycle" when the slot label is not one of the cycle's labels.
    var serverCheck: String? = nil
}

struct ImportReadSchedule: Equatable, Sendable {
    var label: String
    var kind: ScheduleKind
    var timezone: String?
    var validFrom: String?
    var validTo: String?
    var week1Monday: String?
    var week1Source: String?
    var cycle: ScheduleCycle?
    var exceptDates: [String]
    var replacesRef: String?
    var weeklyPattern: Bool
    var truncated: Bool
    var hasParallel: Bool
    var entries: [ImportReadEntry]
}

struct ImportReadResult: Equatable, Sendable {
    var document: ImportReadDocument
    var facts: [ImportReadFact]
    var schedule: ImportReadSchedule?
    var agreement: Double?
    var dropped: Int
}

enum ImportResponseParser {
    static let maxFacts = 12
    static let maxEntries = 150

    /// Strict, bounded parse. nil = not an import answer (the job backs off and retries).
    static func parse(_ json: JSONValue) -> ImportReadResult? {
        guard let doc = json["document"]?.objectValue else { return nil }
        let quality = doc["quality"]?.stringValue ?? "ok"
        let document = ImportReadDocument(
            title: doc["title"]?.stringValue.map { String($0.prefix(MemoryDocument.titleChars)) },
            kindGuess: doc["kind_guess"]?.stringValue.map { String($0.prefix(24)) },
            summary: doc["summary"]?.stringValue.map { String($0.prefix(MemoryDocument.summaryChars)) },
            quality: ["ok", "partial", "unreadable"].contains(quality) ? quality : "ok",
            language: doc["language"]?.stringValue)
        var facts: [ImportReadFact] = []
        for row in (json["facts"]?.arrayValue ?? []).prefix(maxFacts) {
            guard let text = row["text"]?.stringValue, !text.isEmpty, text.count <= MemoryLimits.voiceText else { continue }
            facts.append(ImportReadFact(text: text, kind: row["kind"]?.stringValue ?? "fact", person: row["person"]?.stringValue,
                                        when: row["when"]?.stringValue,
                                        evidence: row["evidence"]?.stringValue.map { String($0.prefix(40)) },
                                        replacesText: row["replaces_text"]?.stringValue))
        }
        var schedule: ImportReadSchedule?
        if let s = json["schedule"]?.objectValue {
            // Review fix: the cycle first. The server sends `cycle_slot` and `anchor_slot` as LABELS ("A", "odd");
            // they become indexes into `labels` here.
            var cycle: ScheduleCycle?
            if let c = s["cycle"]?.objectValue, let length = c["length"]?.intValue, ScheduleCycle.lengthRange.contains(length) {
                let labels = (c["labels"]?.arrayValue ?? []).compactMap(\.stringValue).prefix(length).map { String($0.prefix(12)) }
                var parsed = ScheduleCycle(length: length, labels: labels.count == length ? Array(labels)
                                           : (0..<length).map { String(UnicodeScalar(UInt8(65 + $0))) })
                if let monday = isoDate(c["anchor_monday"]), let slot = slotIndex(c["anchor_slot"], cycle: parsed) {
                    parsed.anchorMonday = monday
                    parsed.anchorSlot = slot
                }
                cycle = parsed
            }
            var entries: [ImportReadEntry] = []
            for row in (s["entries"]?.arrayValue ?? []).prefix(maxEntries) {
                if let entry = parseEntry(row, cycle: cycle) { entries.append(entry) }
            }
            schedule = ImportReadSchedule(
                label: String((s["label"]?.stringValue ?? "Timetable").prefix(ScheduleEntry.titleChars)),
                kind: ScheduleKind(rawValue: s["kind"]?.stringValue ?? "other") ?? .other,
                timezone: s["timezone"]?.stringValue.flatMap { TimeZone(identifier: $0) != nil ? $0 : nil },
                validFrom: isoDate(s["valid_from"]), validTo: isoDate(s["valid_to"]), week1Monday: isoDate(s["week1_monday"]),
                week1Source: s["week1_source"]?.stringValue, cycle: cycle,
                exceptDates: (s["except_dates"]?.arrayValue ?? []).compactMap { isoDate($0) },
                replacesRef: s["replaces_ref"]?.stringValue,
                weeklyPattern: s["weekly_pattern"]?.boolValue ?? true, truncated: s["truncated"]?.boolValue ?? false,
                hasParallel: s["has_parallel"]?.boolValue ?? false, entries: entries)
        }
        let readers = json["readers"]?.objectValue
        let agreement: Double? = {
            switch readers?["agreement"] {
            case .double(let v)?: return v
            case .int(let v)?: return Double(v)
            default: return nil
            }
        }()
        return ImportReadResult(document: document, facts: facts, schedule: schedule, agreement: agreement,
                                dropped: readers?["dropped_by_validation"]?.intValue ?? 0)
    }

    /// A slot label ("A", "odd", case-insensitive) or an index -> the 0-based slot; nil when absent or unknown.
    static func slotIndex(_ value: JSONValue?, cycle: ScheduleCycle?) -> Int? {
        guard let value, let cycle else { return nil }
        if let index = value.intValue { return (0..<cycle.length).contains(index) ? index : nil }
        guard let label = value.stringValue?.trimmingCharacters(in: .whitespaces), !label.isEmpty else { return nil }
        return cycle.labels.firstIndex { $0.caseInsensitiveCompare(label) == .orderedSame }
    }

    static func parseEntry(_ row: JSONValue, cycle: ScheduleCycle? = nil) -> ImportReadEntry? {
        guard let start = row["start"]?.stringValue, let end = row["end"]?.stringValue,
              ImportTime.minutes(start) != nil, ImportTime.minutes(end) != nil,
              let title = row["title"]?.stringValue, !title.isEmpty else { return nil }
        let weekday = row["weekday"]?.intValue
        if let weekday, !(1...7).contains(weekday) { return nil }
        let dates = row["dates"]?.arrayValue?.compactMap { isoDate($0) }
        guard weekday != nil || (dates?.isEmpty == false) || row["date_ranges"]?.arrayValue?.isEmpty == false else { return nil }
        let ranges: [DateRange]? = row["date_ranges"]?.arrayValue?.compactMap { r in
            guard let from = isoDate(r["from"]), let to = isoDate(r["to"]) else { return nil }
            return DateRange(from: from, to: to)
        }
        // Review fix: `reconcile_schedules` sends ONE object {title?, location?} (the second reader's values); a list
        // is accepted too.
        let altRows: [JSONValue] = row["alternatives"]?.arrayValue ?? (row["alternatives"]?.objectValue != nil ? [row["alternatives"]!] : [])
        let alternatives: [ImportReadAlternative]? = altRows.prefix(4).compactMap { alt -> ImportReadAlternative? in
            let a = ImportReadAlternative(title: alt["title"]?.stringValue.map { String($0.prefix(ScheduleEntry.titleChars)) },
                                          location: alt["location"]?.stringValue.map { String($0.prefix(ScheduleEntry.locationChars)) })
            return a.title == nil && a.location == nil ? nil : a
        }
        var serverCheck = row["check"]?.stringValue == "weeks" ? "weeks" : nil
        var cycleSlot: Int?
        if let raw = row["cycle_slot"], raw != .null {
            cycleSlot = slotIndex(raw, cycle: cycle)
            // A slot the cycle does not name (or no cycle at all): kept, hedged.
            if cycleSlot == nil { serverCheck = serverCheck ?? "cycle" }
        }
        return ImportReadEntry(
            weekday: weekday, start: ImportTime.normalised(start) ?? start, end: ImportTime.normalised(end) ?? end,
            title: String(title.prefix(ScheduleEntry.titleChars)),
            shortTitle: row["short_title"]?.stringValue.map { String($0.prefix(ScheduleEntry.shortTitleChars)) },
            kind: row["kind"]?.stringValue.map { String($0.prefix(40)) },
            location: row["location"]?.stringValue.map { String($0.prefix(ScheduleEntry.locationChars)) },
            group: row["group"]?.stringValue.map { String($0.prefix(80)) },
            weeks: row["weeks"]?.stringValue.map { String($0.prefix(80)) },
            cycleSlot: cycleSlot, dateRanges: ranges?.isEmpty == true ? nil : ranges,
            dates: dates?.isEmpty == true ? nil : dates,
            timePrinted: row["time_printed"]?.boolValue ?? false,
            evidence: row["evidence"]?.stringValue.map { String($0.prefix(40)) },
            agreement: EntryAgreement(rawValue: row["agreement"]?.stringValue ?? "first") ?? .unknown,
            alternatives: alternatives?.isEmpty == true ? nil : alternatives,
            notes: row["notes"]?.stringValue.map { String($0.prefix(ScheduleEntry.notesChars)) },
            weeksText: row["weeks_text"]?.stringValue.map { String($0.prefix(80)) }, serverCheck: serverCheck)
    }

    /// `YYYY-MM-DD` only.
    static func isoDate(_ value: JSONValue?) -> String? {
        guard let text = value?.stringValue, ImportDates.parse(text) != nil else { return nil }
        return text
    }
}

// MARK: - Times, dates and weeks (shared by the guards, the iCal parser and the importer)

enum ImportTime {
    /// "HH:MM" -> minutes after midnight (00:00-24:00).
    static func minutes(_ text: String) -> Int? {
        let parts = text.split(separator: ":")
        guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]), parts[1].count == 2,
              (0...24).contains(h), (0...59).contains(m), h * 60 + m <= 24 * 60 else { return nil }
        return h * 60 + m
    }

    /// "9:05" -> "09:05".
    static func normalised(_ text: String) -> String? {
        guard let m = minutes(text) else { return nil }
        return format(m)
    }

    static func format(_ minutes: Int) -> String { String(format: "%02d:%02d", minutes / 60, minutes % 60) }
}

enum ImportDates {
    /// Gregorian calendar in a zone.
    static func calendar(_ timezone: String) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: timezone) ?? TimeZone(identifier: "UTC")!
        c.firstWeekday = 2
        return c
    }

    /// `YYYY-MM-DD` -> (y, m, d), validated.
    static func parse(_ text: String) -> DateComponents? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]), (1...12).contains(m), (1...31).contains(d)
        else { return nil }
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        guard let date = c.date(from: DateComponents(year: y, month: m, day: d)),
              c.component(.day, from: date) == d else { return nil }
        return DateComponents(year: y, month: m, day: d)
    }

    /// Local midnight of an ISO date in `calendar`'s zone.
    static func date(_ text: String, in calendar: Calendar) -> Date? {
        guard let c = parse(text) else { return nil }
        return calendar.date(from: c)
    }

    static func string(_ date: Date, in calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// ISO weekday 1 (Mon) … 7 (Sun) of a local date.
    static func isoWeekday(_ date: Date, in calendar: Calendar) -> Int {
        let w = calendar.component(.weekday, from: date)   // 1 = Sunday
        return w == 1 ? 7 : w - 1
    }

    static func addDays(_ text: String, _ days: Int, in calendar: Calendar) -> String? {
        guard let d = date(text, in: calendar), let moved = calendar.date(byAdding: .day, value: days, to: d) else { return nil }
        return string(moved, in: calendar)
    }
}

enum ImportWeeks {
    private static let pattern = try! NSRegularExpression(pattern: #"^\d{1,2}(-\d{1,2})?(,\d{1,2}(-\d{1,2})?)*$"#)

    /// "1-5,7-11" (spaces allowed) -> [1...5, 7...11]; nil = malformed (the entry is kept, `check: weeks`).
    static func parse(_ text: String) -> [ClosedRange<Int>]? {
        let compact = text.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\u{2013}", with: "-")
            .replacingOccurrences(of: "\u{2014}", with: "-")
        let ns = compact as NSString
        guard !compact.isEmpty, pattern.firstMatch(in: compact, range: NSRange(location: 0, length: ns.length)) != nil else { return nil }
        var out: [ClosedRange<Int>] = []
        for part in compact.split(separator: ",") {
            let bounds = part.split(separator: "-").compactMap { Int($0) }
            guard let lo = bounds.first, let hi = bounds.last, lo >= 1, hi <= 60, lo <= hi else { return nil }
            out.append(lo...hi)
        }
        return out
    }
}

// MARK: - Wire text (review fix: the server counts code points and refuses control characters)

enum ImportWireText {
    /// The first `limit` Unicode scalars (Python's `len`), never more.
    static func prefixScalars(_ text: String, _ limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard text.unicodeScalars.count > limit else { return text }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: text.unicodeScalars.prefix(limit))
        return String(view)
    }

    /// A text part's body: CRLF / CR -> LF, other control characters (tab and LF kept) -> space.
    static func body(_ text: String) -> String {
        let unified = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var view = String.UnicodeScalarView()
        for scalar in unified.unicodeScalars {
            if scalar == "\n" || scalar == "\t" || !scalar.properties.generalCategory.isControl {
                view.append(scalar)
            } else {
                view.append(" ")
            }
        }
        return String(view)
    }

    /// One line (labels, titles, notes): every run of whitespace or control characters -> one space, trimmed, cut to
    /// `limit` scalars (trailing space removed again).
    static func line(_ text: String, limit: Int) -> String {
        var view = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.properties.generalCategory.isControl {
                pendingSpace = !view.isEmpty
                continue
            }
            if pendingSpace { view.append(" "); pendingSpace = false }
            view.append(scalar)
        }
        return prefixScalars(String(view), limit).trimmingCharacters(in: .whitespaces)
    }
}

private extension Unicode.GeneralCategory {
    var isControl: Bool { self == .control }
}
