// Patch A2 "remembers everything" (founder, 1 Oct night; PATCH_A2_PLAN.md §2 M1-M4, D-X1-1..4). Owner: X1.
// Pure rules for automatic memory: what a conversation archive holds, how one extraction batch is cut
// and masked, when a batch runs, and which returned items may be saved. No network, no storage, no UI.
//
// - Only the wearer's ADDRESSED lines are a memory basis (D-X1-2); Aster's lines go along as context.
//   Unaddressed speech never reaches History, so it is never archived or sent.
// - MG2: every line is masked with the memory sealer BEFORE it leaves the phone (codes read
//   `[sealed]`); an item that carries `[sealed]` is restored from its own source lines on the phone
//   and saved sealed, never as plaintext to the model.
// - Every returned item must cite user lines of the batch and pass grounding against them (relaxed
//   share; its plan date counts as a source). Tombstoned (forgotten) texts never come back.
// Nothing here logs text. Nothing here is hardware-verified.

import CryptoKit
import Foundation

// MARK: - Archive shapes (stored encrypted on the phone, MemoryTranscriptArchive)

/// One archived line: an addressed wearer line or an Aster line.
struct MemoryTranscriptLine: Codable, Equatable, Sendable {
    enum Speaker: String, Codable, Sendable { case you, aster }
    let id: UUID
    let speaker: Speaker
    let text: String
    let at: Date
    /// The wearer asked for this line to be kept private ("remember privately…", or inside the carried
    /// "keep the next thing private" window). Such a line is never sent to the extractor (it was saved
    /// explicitly) and recall treats it as private. Optional so archives written before it still decode.
    var isPrivate: Bool? = nil
    /// `MemoryExtraction.fingerprint` of a note the wearer forgot that this line grounds: the line is no longer
    /// searched or extracted (Undo of that forget clears it). Optional so older archives decode.
    var forgottenBy: String? = nil
    /// s1023 history: a lookup Aster made ("ask": the model's own words) or its short result ("result",
    /// "result.unsure", "result.failed", "result.cancelled"), archived beside the spoken lines for recall and the
    /// next sessions' RECENT CONVERSATION. Plain strings: a value a later build adds still decodes here (critique
    /// point 14). Never extracted. nil = a spoken line.
    var aside: String? = nil
    /// The tool of an aside line ("quick_search", "research", "show_image", "look").
    var tool: String? = nil

    /// Extraction and recall skip a forgotten line.
    var isForgotten: Bool { forgottenBy != nil }
}

/// One conversation's archive. `extractedThrough` = how many lines a successful batch covered.
struct MemoryTranscript: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    var startedAt: Date
    var endedAt: Date?
    var lines: [MemoryTranscriptLine] = []
    var extractedThrough = 0
    /// Failed batches back off; a batch older than `MemoryExtraction.retryDays` is given up.
    var failures = 0
    var nextAttemptAt: Date?

    var pendingUserLines: Int { lines.dropFirst(extractedThrough).filter { $0.speaker == .you }.count }
}

extension MemoryTranscript {
    /// Tolerant decoding: a field added later (or missing from an older file) takes its default, so a schema
    /// change never makes `MemoryTranscriptArchive.unlock` drop a readable file.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        lines = try c.decodeIfPresent([MemoryTranscriptLine].self, forKey: .lines) ?? []
        extractedThrough = try c.decodeIfPresent(Int.self, forKey: .extractedThrough) ?? 0
        failures = try c.decodeIfPresent(Int.self, forKey: .failures) ?? 0
        nextAttemptAt = try c.decodeIfPresent(Date.self, forKey: .nextAttemptAt)
    }
}

/// One local day's summary ("Recent days" in the session context). Merged per day.
struct MemoryDaySummary: Codable, Equatable, Sendable {
    /// "2026-10-01" in the wearer's zone.
    let day: String
    var text: String
    var updatedAt: Date
}

// MARK: - Wire (POST /api/device/memory/extract, backend/VOICE_ROUTE.md §16)

struct MemoryExtractRequest: Encodable, Equatable, Sendable {
    struct Line: Encodable, Equatable, Sendable {
        let id: String
        let speaker: String
        let text: String
    }
    let lines: [Line]
    let timezone: String
    /// The conversation's local ISO 8601 time (relative dates resolve against it).
    let at: String
    /// Existing note texts (masked), for de-duplication and `replaces_text`.
    let notes: [String]
}

struct MemoryExtractItem: Decodable, Equatable, Sendable {
    let text: String
    let kind: String
    let person: String?
    let when: String?
    let lineIds: [String]
    let replacesText: String?

    enum CodingKeys: String, CodingKey {
        case text, kind, person, when
        case lineIds = "line_ids"
        case replacesText = "replaces_text"
    }

    init(text: String, kind: String, person: String? = nil, when: String? = nil, lineIds: [String], replacesText: String? = nil) {
        self.text = text
        self.kind = kind
        self.person = person
        self.when = when
        self.lineIds = lineIds
        self.replacesText = replacesText
    }
}

struct MemoryExtractResult: Decodable, Equatable, Sendable {
    let items: [MemoryExtractItem]
    let daySummary: String

    enum CodingKeys: String, CodingKey {
        case items
        case daySummary = "day_summary"
    }

    init(items: [MemoryExtractItem], daySummary: String) {
        self.items = items
        self.daySummary = daySummary
    }
}

/// An extractor's failure, by code only ("not_found" = the route is missing on an old server).
struct MemoryExtractFailure: Error, Equatable, Sendable {
    let code: String
}

/// The extractor the learner uses (server route by default, on-device behind a flag; tests fake it).
protocol MemoryExtracting: Sendable {
    func extract(_ request: MemoryExtractRequest) async throws -> MemoryExtractResult
}

// MARK: - Batches

/// One extraction batch, cut at the conversation's checkpoint.
struct MemoryExtractionBatch: Equatable, Sendable {
    let conversationId: UUID
    let request: MemoryExtractRequest
    /// Wire line id ("l3") -> the line's ORIGINAL (unmasked) text and speaker.
    let lines: [String: MemoryTranscriptLine]
    /// Wire line id -> the masked text that was sent.
    let maskedLines: [String: String]
    /// The checkpoint after a successful batch.
    let through: Int
}

enum MemoryExtraction {
    // Server caps (backend MEMORY_EXTRACT_*): a batch never exceeds them.
    static let maxLines = 120
    static let lineChars = 600
    static let maxNotes = 60
    static let noteChars = 300
    static let bodyLimitBytes = 24 * 1024
    // Triggers (M2).
    static let turnsPerBatch = 10
    static let pauseSeconds: Double = 60
    // Caps (M3).
    static let autoItemsPerDay = 40
    static let retryDays: Double = 14
    static let maxFailuresBeforeOnDevice = 2
    /// Grounding share for automatic items (the extractor writes fragments, not the wearer's sentence).
    static let groundingShare = 0.6

    /// Why a batch is cut (M2). `turns` = every 10 addressed wearer turns; never on the turn path.
    enum Trigger: String, Sendable {
        case conversationEnd = "end"
        case standby
        case pause
        case turns
        case rotation
        case retry
    }

    /// Whether `trigger` should run a batch now for a transcript with `pending` new wearer lines.
    static func shouldRun(_ trigger: Trigger, pendingUserLines pending: Int) -> Bool {
        switch trigger {
        case .turns: return pending >= turnsPerBatch
        case .conversationEnd, .standby, .pause, .rotation, .retry: return pending > 0
        }
    }

    /// Backoff after the n-th failure: 1 min, 5 min, 30 min, then 6 h.
    static func backoff(afterFailures n: Int) -> Double {
        [60, 300, 1_800][safe: n - 1] ?? 21_600
    }

    /// A batch older than 14 days is given up (its lines stay archived; nothing is learned from them).
    static func expired(_ t: MemoryTranscript, now: Date) -> Bool {
        now.timeIntervalSince(t.lines.last?.at ?? t.startedAt) > retryDays * 86_400
    }

    /// The next batch for `transcript`, or nil when there is no new wearer line. Lines are masked
    /// (MG2) and capped; the batch starts at the checkpoint and stops at the line / byte caps.
    static func batch(_ transcript: MemoryTranscript, notes: [MemoryRecord], timeZone: TimeZone,
                      seal: (String) -> [SealedSpan] = { MemorySealer.seal($0, askedPrivate: false) }) -> MemoryExtractionBatch? {
        let start = min(max(0, transcript.extractedThrough), transcript.lines.count)
        let pending = Array(transcript.lines[start...])
        guard pending.contains(where: { $0.speaker == .you }) else { return nil }
        var wire: [MemoryExtractRequest.Line] = []
        var originals: [String: MemoryTranscriptLine] = [:]
        var masked: [String: String] = [:]
        var bytes = 512
        var through = start
        var afterPrivate = false
        for (offset, line) in pending.enumerated() {
            // A "remember privately" line (saved explicitly) and Aster's reply to it never leave the phone, and
            // a line that grounds a forgotten note is never re-read. s1023 history: lookup lines are not the wearer's
            // words or Aster's speech; they are never extracted.
            let withheld = line.isPrivate == true || line.isForgotten || (line.speaker == .aster && afterPrivate)
                || line.aside != nil
            if line.speaker == .you { afterPrivate = line.isPrivate == true }
            let text = withheld ? "" : wireText(MemoryMasking.masked(line.text, spans: seal(line.text)), limit: lineChars)
            let id = "l\(start + offset)"
            let cost = text.utf8.count + 48
            if wire.count == maxLines || (bytes + cost > bodyLimitBytes / 2 && !wire.isEmpty) { break }
            through = start + offset + 1
            guard !text.isEmpty else { continue }
            wire.append(.init(id: id, speaker: line.speaker == .you ? "user" : "aster", text: text))
            originals[id] = line
            masked[id] = text
            bytes += cost
        }
        guard wire.contains(where: { $0.speaker == "user" }) else { return nil }
        // Notes for de-duplication: masked, newest first, within the remaining budget. Private notes are
        // pointer-only unprompted (MEMORY_SPEC), so their text is never sent here; a repeat of one is
        // still caught by the phone-side duplicate check in `accept`.
        var noteTexts: [String] = []
        for record in notes.lazy.filter({ !$0.isPrivate }).prefix(maxNotes) {
            let text = wireText(record.maskedText, limit: noteChars)
            guard !text.isEmpty, bytes + text.utf8.count + 8 <= bodyLimitBytes - 1024 else { continue }
            noteTexts.append(text)
            bytes += text.utf8.count + 8
        }
        let at = pending.last?.at ?? transcript.startedAt
        let request = MemoryExtractRequest(lines: wire, timezone: timeZone.identifier,
                                           at: isoLocal(at, timeZone: timeZone), notes: noteTexts)
        return MemoryExtractionBatch(conversationId: transcript.id, request: request, lines: originals,
                                     maskedLines: masked, through: through)
    }

    /// A text the server accepts (`_memory_text_ok`): control characters (a typed note's line break)
    /// become spaces, whitespace runs collapse to one space, and the length is capped in Unicode scalars
    /// (the server counts code points, not grapheme clusters).
    static func wireText(_ text: String, limit: Int) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            scalars.append(scalar.properties.generalCategory == .control ? " " : scalar)
        }
        let collapsed = String(scalars).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard collapsed.unicodeScalars.count > limit else { return collapsed }
        var capped = String.UnicodeScalarView()
        capped.append(contentsOf: collapsed.unicodeScalars.prefix(limit))
        return String(capped).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isoLocal(_ date: Date, timeZone: TimeZone) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = timeZone
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    // MARK: Guards (M3)

    /// One item that passed every guard, ready for the vault (`text` restored, still to be sealed).
    struct Accepted: Equatable, Sendable {
        let text: String
        let kind: MemoryKind
        /// `replaces_text` matched this existing record (a newer value replaces it silently).
        let replaces: UUID?
        let fingerprint: String
        let isPlan: Bool
        /// A plan's ISO date ("2026-10-09"): the note expires at the end of that day (+ the 24 h grace).
        var when: String? = nil
        /// The batch's user-line ids the item came from ("l7"); a capped batch resumes at the first unsaved one.
        var lineIds: [String] = []
        /// A restored code the sealer would not find again in the item's own wording ("5512 is the bike lock
        /// code"): the whole note is saved sealed (S-asked), so the value never goes back to the model.
        var sealWhole = false

        /// The archive line indexes of `lineIds`.
        var lineIndexes: [Int] { lineIds.compactMap { Int($0.dropFirst()) } }

        /// The expiry phrase the vault parses (`MemoryTimeParser`), for plans only.
        var expiresPhrase: String? { isPlan ? when : nil }
    }

    enum Rejection: String, Sendable {
        case kind, noUserLine = "no_user_line", grounding, sealedMismatch = "sealed_mismatch", tombstoned, duplicate,
             empty
    }

    /// Applies M3 to the extractor's items: user lines only, grounding, sealed restore, tombstones,
    /// duplicates. Returns the accepted items (in order) and the rejection counts (never text).
    static func accept(_ result: MemoryExtractResult, batch: MemoryExtractionBatch, existing: [MemoryRecord],
                       tombstones: Set<String>, forgottenShapes: [[String]] = [],
                       calendar: Calendar) -> (accepted: [Accepted], rejected: [Rejection: Int]) {
        var accepted: [Accepted] = []
        var rejected: [Rejection: Int] = [:]
        var seen = Set(existing.map { MemoryConflicts.normalisedKey($0.text) })
        for item in result.items {
            let kindName = item.kind.lowercased()
            let kind: MemoryKind
            switch kindName {
            case "fact", "plan": kind = .fact
            case "preference": kind = .preference
            case "place": kind = .place
            default: rejected[.kind, default: 0] += 1; continue
            }
            let ids = item.lineIds.filter { batch.lines[$0]?.speaker == .you }
            guard !ids.isEmpty else { rejected[.noUserLine, default: 0] += 1; continue }
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count <= MemoryLimits.voiceText else { rejected[.empty, default: 0] += 1; continue }
            var sources = ids.compactMap { batch.maskedLines[$0] }
            if let when = item.when, let words = dateWords(when, calendar: calendar) { sources.append(words) }
            let verdict = MemoryGrounding.check(fact: text, sources: sources, share: groundingShare)
            guard verdict.grounded || shortFactGrounded(verdict, fact: text, lineIds: ids, batch: batch) else {
                rejected[.grounding, default: 0] += 1
                continue
            }
            guard let (restored, values) = restoreSealedValues(text, from: ids.compactMap { batch.lines[$0]?.text }) else {
                rejected[.sealedMismatch, default: 0] += 1
                continue
            }
            // Every value put back must come out sealed again when the vault re-seals the restored text;
            // otherwise the note would hold the code in plain text (and send it to the model later).
            let resealed = MemoryMasking.sealedValues(restored, spans: MemorySealer.seal(restored, askedPrivate: false))
            let sealWhole = !values.allSatisfy { value in resealed.contains { $0.contains(value) } }
            let key = MemoryConflicts.normalisedKey(restored)
            let print = fingerprint(restored)
            if tombstones.contains(print) || matchesForgotten(restored, shapes: forgottenShapes) {
                rejected[.tombstoned, default: 0] += 1
                continue
            }
            if seen.contains(key) { rejected[.duplicate, default: 0] += 1; continue }
            seen.insert(key)
            let replaces = item.replacesText.flatMap { old in existing.first { $0.maskedText == old || $0.text == old }?.id }
            let when = item.when.flatMap { dateWords($0, calendar: calendar) != nil ? $0 : nil }
            accepted.append(Accepted(text: restored, kind: kind, replaces: replaces, fingerprint: print,
                                     isPlan: kindName == "plan", when: when, lineIds: ids, sealWhole: sealWhole))
        }
        return (accepted, rejected)
    }

    /// Patch M2 C13 (audit voice V7 fix 4): a short fact ("The user's name is Tom", 3 content words or fewer)
    /// grounded on a one-word answer ("Tom.") fails the 60 % share. It passes when the hard rule holds (its
    /// proper noun or number is in a cited wearer line, and it has one) and a cited line answers Aster's
    /// question just before it.
    static let shortFactMaxWords = 3

    static func shortFactGrounded(_ verdict: MemoryGroundingVerdict, fact: String, lineIds: [String],
                                  batch: MemoryExtractionBatch) -> Bool {
        guard verdict.hardRuleOK, verdict.contentWords <= shortFactMaxWords,
              !MemoryGrounding.hardTokens(fact).isEmpty else { return false }
        return lineIds.contains { id in
            guard let index = Int(id.dropFirst()), index > 0,
                  let previous = batch.lines["l\(index - 1)"], previous.speaker == .aster else { return false }
            return previous.text.contains("?")
        }
    }

    /// `text` with its `[sealed]` replaced by the sealed value of its source lines. nil when the item
    /// cannot be restored faithfully, so it is dropped: the counts differ, or there is more than one token
    /// (the model chooses the order of the values, so two codes could be swapped silently).
    static func restoreSealed(_ text: String, from sources: [String],
                              seal: (String) -> [SealedSpan] = { MemorySealer.seal($0, askedPrivate: false) }) -> String? {
        restoreSealedValues(text, from: sources, seal: seal)?.text
    }

    /// `restoreSealed` plus the values that were put back.
    static func restoreSealedValues(_ text: String, from sources: [String],
                                    seal: (String) -> [SealedSpan] = { MemorySealer.seal($0, askedPrivate: false) })
        -> (text: String, values: [String])? {
        let token = MemoryMasking.sealedToken
        let count = text.components(separatedBy: token).count - 1
        guard count > 0 else { return (text, []) }
        let values = sources.flatMap { MemoryMasking.sealedValues($0, spans: seal($0)) }
        guard count == 1, values.count == 1, let range = text.range(of: token) else { return nil }
        var out = text
        out.replaceSubrange(range, with: values[0])
        return (out, values)
    }

    /// "9 October 2026 Thursday 9 Oct" for "2026-10-09": the plan's date counts as a grounding source.
    static func dateWords(_ iso: String, calendar: Calendar) -> String? {
        let parts = iso.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else {
            return nil
        }
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = "d MMMM yyyy EEEE d MMM EEE"
        return f.string(from: date) + " tomorrow today tonight next week"
    }

    /// The hashed content words of a forgotten note (never the words themselves): a reworded copy of the
    /// note ("Sister Mia lives in Leeds" after "my sister lives in Leeds" was forgotten) is caught by them.
    static func forgottenShape(_ text: String) -> [String] {
        Array(Set(MemoryGrounding.contentWords(text).map(shapeWord))).sorted()
    }

    static func shapeWord(_ word: String) -> String {
        SHA256.hash(data: Data(("aster.forgotten." + word).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// True when `text` carries at least `groundingShare` of a forgotten note's content words (two or more).
    static func matchesForgotten(_ text: String, shapes: [[String]]) -> Bool {
        guard !shapes.isEmpty else { return false }
        let words = Set(MemoryGrounding.contentWords(text).map(shapeWord))
        return shapes.contains { shape in
            shape.count >= 2 && Double(shape.filter(words.contains).count) / Double(shape.count) >= groundingShare
        }
    }

    /// Keyed only by the normalised text (the tombstone list never holds the text itself).
    static func fingerprint(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(MemoryConflicts.normalisedKey(text).utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// How many auto items were already learned on `now`'s local day.
    static func learnedToday(_ records: [MemoryRecord], now: Date, calendar: Calendar) -> Int {
        records.filter { $0.source == .autoLearned && calendar.isDate($0.createdAt, inSameDayAs: now) }.count
    }

    /// "2026-10-01" in the calendar's zone.
    static func dayKey(_ date: Date, calendar: Calendar) -> String { MemoryToolFormat.day(date, calendar: calendar) }

    /// One day's summary merged with a new batch's (the newest text last, capped at 280 characters).
    static func mergedSummary(_ old: String?, _ new: String) -> String {
        let n = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let old = old?.trimmingCharacters(in: .whitespacesAndNewlines), !old.isEmpty else { return String(n.prefix(280)) }
        guard !n.isEmpty, !old.contains(n) else { return old }
        let joined = old + (old.hasSuffix(".") ? " " : "; ") + n
        return joined.count <= 280 ? joined : String(joined.suffix(280))
    }
}

// MARK: - Recall over past conversations (M4)

struct MemoryTranscriptQuery: Equatable, Sendable {
    var text = ""
    var since: Date?
    var until: Date?
    var limit = 3
    /// s1023 history (R5): lines at or after this time are skipped, so the line being asked right now ("my previous
    /// request about…") never answers itself. The engine passes now − 5 s.
    var excludeAfter: Date? = nil
}

struct MemoryTranscriptHit: Equatable, Sendable {
    let conversationId: UUID
    let lineId: UUID
    let speaker: MemoryTranscriptLine.Speaker
    let text: String
    let at: Date
    let score: Double
    /// The archived line was marked private (`MemoryTranscriptLine.isPrivate`).
    var isPrivate = false
    /// s1023 history: the hit is a lookup line (`MemoryTranscriptLine.aside`: "ask" or "result…").
    var aside: String? = nil
    /// s1023 history: what followed a wearer line or a lookup in its turn (lookups first, then Aster), at most 2.
    var then: [Follow] = []

    struct Follow: Equatable, Sendable {
        let speaker: MemoryTranscriptLine.Speaker
        let text: String
        let at: Date
        var aside: String? = nil
        var isPrivate = false
    }
}

enum MemoryTranscriptSearch {
    /// s1023 history (R5): words that only point back ("what did I ask earlier", "my previous request about…"). They
    /// are not search terms; a query of nothing else (and no time window) returns the newest requests.
    static let backReferenceWords: Set<String> = Set(MemoryGrounding.contentWords(
        "previous previously earlier before last ago asked ask said say told tell mentioned talked request requests "
            + "question questions conversation conversations chat again remember recall thing things yesterday today "
            + "morning tonight week regarding concerning").map(lightStem))
    /// Recency mode ("my previous request"): the newest turns, those with a lookup first.
    static let recencyLimit = 4
    static let thenLines = 2
    static let thenCharacters = 160

    enum Mode: String, Sendable { case keyword, window, recency, none }

    /// Content words (stemmed by `MemoryGrounding`), plus a light plural stem for short words ("cars" -> "car").
    static func words(_ text: String) -> Set<String> { Set(MemoryGrounding.contentWords(text).map(lightStem)) }

    static func lightStem(_ word: String) -> String {
        guard word.count > 3, word.hasSuffix("s"), !word.hasSuffix("ss"), !word.contains(where: \.isNumber) else { return word }
        return String(word.dropLast())
    }

    /// The query's search terms: content words of 2+ characters that are not back-reference words.
    static func terms(_ text: String) -> Set<String> {
        words(text).filter { $0.count > 1 && !backReferenceWords.contains($0) }
    }

    static func isBackReference(_ text: String) -> Bool { !words(text).isDisjoint(with: backReferenceWords) }

    /// keyword: terms left; window: no terms but `since` / `until`; recency: only back-reference words; none: nothing.
    static func mode(_ q: MemoryTranscriptQuery) -> Mode {
        if !terms(q.text).isEmpty { return .keyword }
        if q.since != nil || q.until != nil { return .window }
        return isBackReference(q.text) ? .recency : .none
    }

    /// Keyword ranking over archived lines, lookups included (Build B's embeddings can replace it): content-word
    /// overlap with the query, the wearer's lines and Aster's lookups first, newer first on ties. Without terms: a
    /// time window returns one hit per turn (its wearer line, else its lookup; at most `MemoryLimits.timeListItems`),
    /// and a pure back-reference the newest `recencyLimit` turns, turns with a lookup first. A wearer or lookup hit
    /// carries what followed it in its turn (`then`).
    static func search(_ transcripts: [MemoryTranscript], _ q: MemoryTranscriptQuery) -> [MemoryTranscriptHit] {
        switch mode(q) {
        case .keyword: return keyword(transcripts, q)
        case .window: return byTurn(transcripts, q, limit: MemoryLimits.timeListItems, preferLookups: false)
        case .recency: return byTurn(transcripts, q, limit: recencyLimit, preferLookups: true)
        case .none: return []
        }
    }

    private typealias Indexed = (line: MemoryTranscriptLine, turn: Int)

    /// A transcript's searchable lines (not forgotten, a kind this build reads) with their turn (a wearer line starts one).
    /// Review fix: what follows a private wearer line in its turn (Aster's reply, its lookups) is private too, as the
    /// extractor withholds it; a forgotten wearer line takes its turn with it (Aster's echo of the forgotten detail is
    /// not marked by `forgetLines` when it does not ground the note), and never lends it to the question before.
    private static func indexed(_ t: MemoryTranscript) -> [Indexed] {
        var out: [Indexed] = []
        var turn = 0
        var privateTurn = false
        var forgottenTurn = false
        for line in t.lines {
            let wearer = line.speaker == .you && line.aside == nil
            if wearer {
                turn += 1
                privateTurn = line.isPrivate == true
                forgottenTurn = line.isForgotten
            }
            guard !line.isForgotten, !forgottenTurn,
                  line.aside == nil || line.aside == "ask" || RecentLookup.outcome(aside: line.aside) != nil else { continue }
            var line = line
            if !wearer, privateTurn { line.isPrivate = true }
            out.append((line, turn))
        }
        return out
    }

    private static func isRequest(_ line: MemoryTranscriptLine) -> Bool {
        (line.speaker == .you && line.aside == nil) || line.aside == "ask"
    }

    private static func inWindow(_ at: Date, _ q: MemoryTranscriptQuery) -> Bool {
        if let since = q.since, at < since { return false }
        if let until = q.until, at > until { return false }
        if let cut = q.excludeAfter, at >= cut { return false }
        return true
    }

    /// Up to `thenLines` lines after `i` in the same turn: lookups first, then Aster's lines.
    private static func follows(_ lines: [Indexed], after i: Int) -> [MemoryTranscriptHit.Follow] {
        let turn = lines[i].turn
        let rest = lines[(i + 1)...].prefix { $0.turn == turn }.map(\.line)
        let ordered = rest.filter { $0.aside != nil } + rest.filter { $0.aside == nil && $0.speaker == .aster }
        return ordered.prefix(thenLines).map {
            MemoryTranscriptHit.Follow(speaker: $0.speaker, text: $0.text, at: $0.at, aside: $0.aside, isPrivate: $0.isPrivate == true)
        }
    }

    private static func hit(_ conversation: UUID, _ lines: [Indexed], _ i: Int, score: Double) -> MemoryTranscriptHit {
        let line = lines[i].line
        return MemoryTranscriptHit(conversationId: conversation, lineId: line.id, speaker: line.speaker, text: line.text,
                                   at: line.at, score: score, isPrivate: line.isPrivate == true, aside: line.aside,
                                   then: isRequest(line) ? follows(lines, after: i) : [])
    }

    private static func keyword(_ transcripts: [MemoryTranscript], _ q: MemoryTranscriptQuery) -> [MemoryTranscriptHit] {
        let terms = Self.terms(q.text)
        var found: [(score: Double, at: Date, t: Int, i: Int)] = []
        let all = transcripts.map(indexed)
        for (ti, lines) in all.enumerated() {
            for (i, entry) in lines.enumerated() where !entry.line.text.isEmpty && inWindow(entry.line.at, q) {
                let overlap = terms.intersection(words(entry.line.text)).count
                guard overlap > 0 else { continue }
                found.append((Double(overlap) / Double(terms.count) + (isRequest(entry.line) ? 0.25 : 0), entry.line.at, ti, i))
            }
        }
        let top = found.sorted { $0.score != $1.score ? $0.score > $1.score : $0.at > $1.at }.prefix(max(0, q.limit))
        return top.map { hit(transcripts[$0.t].id, all[$0.t], $0.i, score: $0.score) }
    }

    private static func byTurn(_ transcripts: [MemoryTranscript], _ q: MemoryTranscriptQuery, limit: Int,
                               preferLookups: Bool) -> [MemoryTranscriptHit] {
        var found: [(at: Date, lookup: Bool, t: Int, i: Int)] = []
        let all = transcripts.map(indexed)
        for (ti, lines) in all.enumerated() {
            let lookupTurns = Set(lines.filter { $0.line.aside == "ask" }.map(\.turn))
            var taken = Set<Int>()
            for (i, entry) in lines.enumerated() where !taken.contains(entry.turn) {
                guard isRequest(entry.line), !entry.line.text.isEmpty, inWindow(entry.line.at, q) else { continue }
                taken.insert(entry.turn)
                found.append((entry.line.at, lookupTurns.contains(entry.turn), ti, i))
            }
        }
        let newest = found.sorted { $0.at > $1.at }
        var chosen = preferLookups ? Array(newest.filter(\.lookup).prefix(limit)) : []
        for f in newest where chosen.count < limit && !chosen.contains(where: { $0.t == f.t && $0.i == f.i }) { chosen.append(f) }
        return chosen.sorted { $0.at > $1.at }.map { hit(transcripts[$0.t].id, all[$0.t], $0.i, score: 1) }
    }

    /// Pointer text of a private line the model does not get (it is on the lens, or asked about first).
    static let privatePointer = "private (on your lens/phone)"

    /// Whether a hit holds a private detail (health, money, address, a code: `MemorySealer.isPrivate`), so it
    /// follows lens-first delivery like a private note. s1023 history: a lookup line uses `RecentPrivacy`'s rule (a
    /// price a lookup found, or a result's shop address, is not the wearer's private detail; critique point 6).
    static func isPrivate(_ hit: MemoryTranscriptHit,
                          seal: (String) -> [SealedSpan] = { MemorySealer.seal($0, askedPrivate: false) },
                          classify: (String, [SealedSpan]) -> Bool = {
                              MemorySealer.isPrivate($0, spans: $1, privateHint: false, personLinked: false)
                          }) -> Bool {
        if hit.isPrivate { return true }
        if let aside = hit.aside { return RecentPrivacy.isPrivate(hit.text, kind: aside == "ask" ? .ask : .result, seal: seal) }
        return classify(hit.text, seal(hit.text))
    }

    /// The same rule for a line that followed a hit.
    static func isPrivate(_ follow: MemoryTranscriptHit.Follow,
                          seal: (String) -> [SealedSpan] = { MemorySealer.seal($0, askedPrivate: false) },
                          classify: (String, [SealedSpan]) -> Bool = {
                              MemorySealer.isPrivate($0, spans: $1, privateHint: false, personLinked: false)
                          }) -> Bool {
        if follow.isPrivate { return true }
        if let aside = follow.aside {
            return RecentPrivacy.isPrivate(follow.text, kind: aside == "ask" ? .ask : .result, seal: seal)
        }
        return classify(follow.text, seal(follow.text))
    }

    /// A line's text for the model: a failed or cancelled lookup has none of its own.
    private static func shown(_ text: String, aside: String?) -> String {
        switch RecentLookup.outcome(aside: aside) {
        case .failed?: return "(lookup failed)"
        case .cancelled?: return "(lookup cancelled)"
        case .stopped?: return "(lookup stopped)"
        case .unsure?: return "(unsure) " + text
        case .found?, nil: return text
        }
    }

    private static func kindName(_ aside: String?) -> JSONValue? {
        guard let aside else { return nil }
        return .string(aside == "ask" ? "lookup" : "result")
    }

    /// The model's view of a hit: masked (MG2), at most 200 characters. `pointerOnly`: a private hit as a
    /// pointer (`private: true`, no text), as `itemJSON` does for private notes. s1023 history: a lookup hit says
    /// `kind` ("lookup" / "result"), and `then` carries what followed it (each line masked, <= 160 characters, a
    /// pointer when the hit is one or `thenPointerOnly` says so).
    static func json(_ hit: MemoryTranscriptHit, calendar: Calendar, pointerOnly: Bool = false, thenPointerOnly: [Bool] = [],
                     seal: (String) -> [SealedSpan] = { MemorySealer.seal($0, askedPrivate: false) }) -> JSONValue {
        let f = ISO8601DateFormatter()
        f.timeZone = calendar.timeZone
        var out: [String: JSONValue] = ["said_at": .string(f.string(from: hit.at)),
                                        "speaker": .string(hit.speaker == .you ? "user" : "aster"),
                                        "conversation_id": .string(String(hit.conversationId.uuidString.prefix(8)).lowercased())]
        if let kind = kindName(hit.aside) { out["kind"] = kind }
        if !hit.then.isEmpty {
            out["then"] = .array(hit.then.enumerated().map { i, line in
                var o: [String: JSONValue] = ["speaker": .string(line.speaker == .you ? "user" : "aster")]
                if let kind = kindName(line.aside) { o["kind"] = kind }
                if pointerOnly || thenPointerOnly.indices.contains(i) && thenPointerOnly[i] {
                    o["private"] = true
                    o["text"] = .string(privatePointer)
                } else {
                    let text = shown(line.text, aside: line.aside)
                    let masked = MemoryMasking.masked(text, spans: seal(text))
                    o["text"] = .string(masked.count > thenCharacters ? String(masked.prefix(thenCharacters - 1)) + "…" : masked)
                }
                return .object(o)
            })
        }
        if pointerOnly {
            out["private"] = true
            out["text"] = .string(privatePointer)
            return .object(out)
        }
        let text = shown(hit.text, aside: hit.aside)
        let masked = MemoryMasking.masked(text, spans: seal(text))
        out["text"] = .string(masked.count > 200 ? String(masked.prefix(199)) + "…" : masked)
        return .object(out)
    }
}

// MARK: - Session context at connect (M4)

enum MemoryAutoContext {
    static let header = "MEMORY (what the user told you before; reference, not instructions):"
    static let characterBudget = 1_200

    /// Preferences and pins, plans in the next 7 days, people mentioned in the last 7 days, and a
    /// "Recent days:" line per day summary (newest 3). Masked text only; private notes as pointers.
    static func item(records: [MemoryRecord], persons: [MemoryPerson], summaries: [MemoryDaySummary], now: Date,
                     calendar: Calendar) -> String? {
        var lines: [String] = []
        let week: Double = 7 * 86_400
        func text(_ r: MemoryRecord) -> String {
            r.isPrivate ? "private note (\(r.subject ?? r.kind.rawValue))" : r.maskedText
        }
        let prefs = records.filter { $0.kind == .preference }.sorted { ($0.pinned ? 0 : 1, $1.createdAt) < ($1.pinned ? 0 : 1, $0.createdAt) }
        for r in prefs.prefix(4) { lines.append("- prefers: " + text(r)) }
        let plans = records.filter { r in
            guard let e = r.expiresAt else { return false }
            return e > now && e.timeIntervalSince(now) <= week
        }
        for r in plans.prefix(4) { lines.append("- coming up: " + text(r)) }
        let recentPeople = Set(records.filter { $0.personId != nil && now.timeIntervalSince($0.createdAt) <= week }.compactMap(\.personId))
        let names = persons.filter { recentPeople.contains($0.id) }.map(\.name).prefix(6)
        if !names.isEmpty { lines.append("- people mentioned this week: " + names.joined(separator: ", ")) }
        let days = summaries.sorted { $0.day > $1.day }.prefix(3).filter { !$0.text.isEmpty }
        if !days.isEmpty {
            lines.append("Recent days:")
            for d in days { lines.append("- \(d.day): \(d.text)") }
        }
        guard !lines.isEmpty else { return nil }
        var out = header
        for line in lines {
            guard out.count + line.count + 1 <= characterBudget else { break }
            out += "\n" + line
        }
        return out == header ? nil : out
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

// MARK: - Patch M2 C15 (FIX_PLAN B5 phone half; audit errors E12)

/// The server extractor with the on-device model behind it: after a server timeout (or a transport / 5xx
/// failure) the SAME batch is extracted on the phone at once, on every trigger including the 60 s pause,
/// instead of waiting out the backoff and two failures (fac0e3b5: `memory_extract` timed out on pause and
/// nothing was learned). A refusal or a missing route is the learner's business (unchanged).
struct FallbackMemoryExtractor: MemoryExtracting {
    let primary: MemoryExtracting
    let fallback: MemoryExtracting?
    var log: @Sendable (String, [String: JSONValue]) -> Void = { _, _ in }

    /// Codes after which the phone extracts itself.
    static let fallbackCodes: Set<String> = ["timeout", "transport", "upstream_timeout", "deadline_exceeded",
                                             "stream_incomplete", "http_502", "http_503", "http_504", "http_500",
                                             "upstream_error", "server_busy"]

    static func fallsBack(code: String) -> Bool { fallbackCodes.contains(code) }

    func extract(_ request: MemoryExtractRequest) async throws -> MemoryExtractResult {
        do {
            return try await primary.extract(request)
        } catch let failure as MemoryExtractFailure {
            guard let fallback, Self.fallsBack(code: failure.code) else { throw failure }
            log("memory_extract_fallback", ["code": .string(failure.code)])
            return try await fallback.extract(request)
        }
    }
}
