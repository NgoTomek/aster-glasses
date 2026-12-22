// Patch M5 shared import types (docs/memory-import-m5/SPEC.md rev 2 §2.1-§2.5, §3.1, §3.5; BUILD_PLAN Step 0).
// Integrator-owned and frozen for M5: a package that needs a change asks the integrator, and M5_INTERFACES.md
// changes in the same edit. Pure (Foundation only), compiled into AsterPocketTests.
//
// Storage rule (SPEC §2.1): documents, thumbnails, document text and schedules live in the SEPARATE import store
// (`Application Support/Memory/import.sqlite`), sealed under `HKDF(MK, "aster-memory-import-v1")`. An M4 build never
// opens them. Imported facts stay ordinary `MemoryRecord`s (`.autoLearned` + `importOrigin` + `documentId`).
//
// Forward tolerance (SPEC §2.1 rule 3): every enum here decodes an unknown raw value as `.unknown`, so a row written
// by a later build never fails a decode on its enums. A row with no known envelope member is kept opaque.
// Nothing here logs text, titles or URLs. Nothing here is hardware-verified.

import Foundation

// MARK: - Tolerant enums

/// A `String` raw enum whose decoder maps any unknown raw value to `unknownCase` instead of failing.
protocol TolerantStringEnum: RawRepresentable, Codable, CaseIterable where RawValue == String {
    static var unknownCase: Self { get }
}

extension TolerantStringEnum {
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? Self.unknownCase
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

// MARK: - Origins (SPEC §2.1 rule 1; strings, never an enum on `MemoryRecord`)

/// `MemoryRecord.importOrigin` / `MemoryDocument.importOrigin` / `ScheduleSet.importOrigin` values.
enum ImportOrigin {
    static let share = "share"
    static let photos = "photos"
    static let files = "files"
    static let paste = "paste"
    static let glasses = "glasses"
    static let web = "web"
    static let ical = "ical"
    static let all: [String] = [share, photos, files, paste, glasses, web, ical]
}

// MARK: - Documents (SPEC §2.3)

enum DocKind: String, TolerantStringEnum, Sendable {
    case image, pdf, text, url, ical
    case unknown
    static var unknownCase: DocKind { .unknown }
}

enum DocStatus: String, TolerantStringEnum, Sendable {
    case reading, done, partial, unreadable, locked, needsSignIn, failed
    case unknown
    static var unknownCase: DocStatus { .unknown }
}

/// One imported document (import store, backed up). No thumbnail inside the row (SPEC §2.3, B4).
struct MemoryDocument: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    /// `ImportOrigin` value.
    var importOrigin: String
    var kind: DocKind
    var title: String
    /// Server `kind_guess` ("timetable", "ticket", "booking", "receipt", "notes", "letter", "article", "other").
    /// A `String` so a new server value never fails a decode.
    var kindGuess: String?
    /// <= `MemoryDocument.summaryChars`.
    var summary: String?
    let createdAt: Date
    var updatedAt: Date
    var mime: String?
    var pageCount: Int?
    /// Hex SHA-256 of the original bytes (accept rule, SPEC §3.5 step 1).
    var sha256: String
    var thumbId: UUID?
    /// <= `MemoryDocument.maxTextParts`.
    var textPartIds: [UUID] = []
    var scheduleSetId: UUID?
    /// <= `MemoryDocument.maxFactIds`.
    var factIds: [UUID] = []
    var status: DocStatus
    /// Optional override of the status wording (SPEC §8); the default wording is `MemoryPresentation`'s (P2).
    var statusLine: String?
    var attempts: Int = 0
    var lastAttemptAt: Date?
    var originalStored: Bool = false
    /// <= `MemoryDocument.urlChars`.
    var url: String?
    /// +1 on every edit; sync and the AES-GCM AAD use it.
    var version: Int = 1

    static let summaryChars = 280
    static let titleChars = 80
    static let maxTextParts = 8
    static let maxFactIds = 12
    static let urlChars = 2_048
}

/// Thumbnail row: local only, never backed up (SPEC §2.3). 160 px long side, JPEG, <= `MemoryLimits.thumbBytes`.
struct DocThumb: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let docId: UUID
    var jpeg: Data

    static let longSidePixels = 160
}

/// One slice of a document's read text (`MemoTranscriptPart`'s shape and 6,000-byte slicing). Sealed with
/// `MemorySealer` on save. Local only, never backed up.
struct MemoryDocTextPart: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let docId: UUID
    let index: Int
    let text: String
    var updatedAt: Date

    static let textBudgetBytes = MemoTranscriptPart.textBudgetBytes
}

// MARK: - Schedules (SPEC §2.4)

enum ScheduleKind: String, TolerantStringEnum, Sendable {
    case classes, work, sport, other
    case unknown
    static var unknownCase: ScheduleKind { .unknown }
}

enum ValidToSource: String, TolerantStringEnum, Sendable {
    case printed, ical, edited, cap
    case unknown
    static var unknownCase: ValidToSource { .unknown }
}

enum ScheduleSetStatus: String, TolerantStringEnum, Sendable {
    case active, replaced, archived
    case unknown
    static var unknownCase: ScheduleSetStatus { .unknown }
}

/// Why an entry is hedged (SPEC §2.4, §4.5, §4.6, §5.6). A `check` is never a question: the entry is used at once.
enum CheckReason: String, TolerantStringEnum, Sendable {
    case single, notPrinted, weeks, edited, note, cycle
    case unknown
    static var unknownCase: CheckReason { .unknown }
}

/// Which reader(s) produced an entry (`reconcile_schedules`, SPEC §4.4).
enum EntryAgreement: String, TolerantStringEnum, Sendable {
    case both, first, second
    case unknown
    static var unknownCase: EntryAgreement { .unknown }
}

/// Inclusive local date range, ISO `YYYY-MM-DD` in the set's timezone.
struct DateRange: Codable, Equatable, Sendable {
    var from: String
    var to: String
}

/// Week A/B (2…4 slots). Until `anchorMonday` is set ("This is Week A"), cycle entries are `check: cycle`.
struct ScheduleCycle: Codable, Equatable, Sendable {
    var length: Int
    var labels: [String]
    /// ISO `YYYY-MM-DD` Monday on which slot `anchorSlot` runs.
    var anchorMonday: String?
    var anchorSlot: Int?

    static let lengthRange = 2...4
}

/// One timetable / rota entry, packed inside a `ScheduleEntryChunk`.
struct ScheduleEntry: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    /// ISO weekday 1 (Mon) … 7 (Sun); nil for date-only entries.
    var weekday: Int?
    /// "HH:MM" 24 h, wall clock in the set's timezone.
    var start: String
    var end: String
    /// <= 80; voice and the Memory page use it.
    var title: String
    /// <= 18, reader-derived, lens only; labelled "derived" on the phone.
    var shortTitle: String?
    var kind: String?
    var location: String?
    var notes: String?
    /// "Lab Group A"; hidden when in `ScheduleSet.hiddenGroups`.
    var group: String?
    /// Normalised academic week numbers; nil = every week inside validity.
    var weeks: [ClosedRange<Int>]?
    /// The printed weeks text, verbatim.
    var weeksText: String?
    /// 0-based slot in `ScheduleSet.cycle`.
    var cycleSlot: Int?
    var dateRanges: [DateRange]?
    /// ISO dates for one-off / exception occurrences.
    var dates: [String]?
    var timePrinted: Bool
    var check: Bool
    var checkReason: CheckReason?
    var latestNoteId: UUID?
    var edited: Bool = false
    var agreement: EntryAgreement

    static let titleChars = 80
    static let shortTitleChars = 18
    static let locationChars = 80
    static let notesChars = 200
}

/// A timetable, rota or per-document set of dated events (import store, backed up).
struct ScheduleSet: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    var label: String
    var kind: ScheduleKind
    /// IANA zone; expansion runs in it (SPEC §5.1).
    var timezone: String
    /// ISO `YYYY-MM-DD`, inclusive.
    var validFrom: String?
    var validTo: String?
    var validToSource: ValidToSource
    var week1Monday: String?
    var anchored: Bool
    var cycle: ScheduleCycle?
    var exceptDates: [String] = []
    var hasParallel: Bool = false
    var hiddenGroups: [String] = []
    var documentIds: [UUID] = []
    /// `ImportOrigin` value.
    var importOrigin: String
    var status: ScheduleSetStatus
    var replacedBy: UUID?
    var replacedAt: Date?
    /// ISO weekdays the set covers (superset rule, SPEC §4.6).
    var weekdayCoverage: [Int] = []
    var truncated: Bool = false
    let createdAt: Date
    var updatedAt: Date
    var version: Int = 1

    /// Open-ended sets end this many weeks after import, `validToSource: cap` (SPEC §2.4).
    static let openEndedWeeks = 16
    /// After this week of an open-ended set the voice answer adds "No end date on this timetable" (SPEC §5.5).
    static let noEndDateNoticeWeek = 12
}

/// Entries packed `MemoryLimits.entriesPerChunk` per row (a 600-entry rota is 15 rows).
/// `updatedAt` is an addition to SPEC §2.4's field list: backed-up rows compete newest-wins on pull.
struct ScheduleEntryChunk: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let setId: UUID
    let index: Int
    var entries: [ScheduleEntry]
    var updatedAt: Date
}

// MARK: - Envelope (SPEC §2.1 rule 2)

/// What one import-store row holds. Exactly one member is set. Sealed with the import data key
/// (`MemoryCrypto.importDataKey`), same AAD shape as `MemoryEnvelope`.
struct ImportEnvelope: Codable, Equatable, Sendable {
    var document: MemoryDocument?
    var thumb: DocThumb?
    var textPart: MemoryDocTextPart?
    var scheduleSet: ScheduleSet?
    var scheduleChunk: ScheduleEntryChunk?

    init(document: MemoryDocument) { self.document = document }
    init(thumb: DocThumb) { self.thumb = thumb }
    init(textPart: MemoryDocTextPart) { self.textPart = textPart }
    init(scheduleSet: ScheduleSet) { self.scheduleSet = scheduleSet }
    init(scheduleChunk: ScheduleEntryChunk) { self.scheduleChunk = scheduleChunk }

    /// The id the row must carry; nil = no member this build knows (an opaque row, SPEC §2.1 rule 3).
    var id: UUID? {
        document?.id ?? thumb?.id ?? textPart?.id ?? scheduleSet?.id ?? scheduleChunk?.id
    }

    /// Newest wins on pull. Thumbs are local only and carry no time.
    var updatedAt: Date? {
        document?.updatedAt ?? textPart?.updatedAt ?? scheduleSet?.updatedAt ?? scheduleChunk?.updatedAt
    }

    /// Thumbs and text parts never go to the backup (SPEC §2.3, §2.5).
    var isBackedUp: Bool { document != nil || scheduleSet != nil || scheduleChunk != nil }
}

/// Result of opening a row that AUTHENTICATED (SPEC §2.1 rule 3). Authentication failures still throw
/// `MemoryVaultError.decryptFailed` and stop the vault; an authenticated row this build cannot read is `.opaque`:
/// not loaded, not deleted, not pushed, counted in Diagnostics.
enum MemoryOpenResult<Envelope: Sendable>: Sendable {
    case envelope(Envelope)
    case opaque
}

// MARK: - Jobs (SPEC §3.1, §3.5; cross-package contract P1/P2/P3 -> P5)

/// One item of an import job. Exactly one of `data`, `fileURL`, `text`, `url` carries the content.
struct ImportJobItem: Equatable, Sendable {
    var kind: DocKind
    /// Uniform type identifier ("public.jpeg", "com.adobe.pdf", "com.apple.ical.ics", …).
    var uti: String
    /// File name or page title; never logged.
    var name: String?
    /// Decrypted bytes held in memory (inbox drain, PhotosPicker). Never written to disk in plaintext.
    var data: Data?
    /// A file in the app container (security-scoped copy from Files).
    var fileURL: URL?
    var text: String?
    /// https / webcal link (SPEC §3.4).
    var url: String?
    /// Hex SHA-256 when the producer already has it (the extension's `sealedMeta`); else the importer computes it.
    var sha256: String?
}

/// One job is always one set (SPEC §3.5 step 1, §4.6 rule 2).
struct ImportJob: Equatable, Sendable, Identifiable {
    let id: UUID
    /// `ImportOrigin` value.
    var origin: String
    var createdAt: Date
    /// IANA zone of the phone at creation (the request's `timezone`).
    var timezone: String
    var items: [ImportJobItem]
    /// The extension cut a long text item.
    var textTruncated: Bool = false
    /// The inbox folder name when the job came from the Share Extension (deleted after the document commit).
    var inboxJobId: String?

    static let maxImages = 10
    static let maxPDFs = 3
}

/// Why `MemoryImporter.submit` refused a job. Wording lives in `MemoryPresentation` (P2, SPEC §8).
enum ImportRefusal: String, TolerantStringEnum, Sendable {
    /// Vault not ready, memory path not `.vault`, or `flagMemoryImport` off: "Couldn't save · Memory is off".
    case memoryOff
    /// `MemoryLimits.documents` reached: "Memory full · Tidy up documents".
    case documentsFull
    case tooMany
    case tooLarge
    case unsupported
    case failed
    case unknown
    static var unknownCase: ImportRefusal { .unknown }
}

/// What `submit` returns once the accept step and the document commit ran. `.accepted` is the "Saved" moment:
/// the vault committed the document rows (SPEC §3.5 step 2). Nothing else may say "Saved".
enum ImportAccept: Equatable, Sendable {
    case accepted(documentIds: [UUID])
    /// Same bytes, document `done` or `partial`: "Already saved", nothing changes.
    case alreadySaved(documentId: UUID)
    /// Same bytes, document failed / unreadable / stale reading: the existing document is re-read (no new row).
    case rereading(documentId: UUID)
    case refused(ImportRefusal)
}

/// Why the inbox is drained (SPEC §3.1 handoff table).
enum InboxDrainReason: String, Sendable {
    case darwin, launch, active, session, manual
}

// MARK: - Schedule read API (P5 owns writes; P2 and P3 read)

/// The active and replaced sets with their entries, as one immutable value for the pure resolver.
struct ScheduleSnapshot: Equatable, Sendable {
    var sets: [ScheduleSet] = []
    /// Entries per set id, chunks already concatenated in `index` order.
    var entries: [UUID: [ScheduleEntry]] = [:]

    static let empty = ScheduleSnapshot()

    var activeSets: [ScheduleSet] { sets.filter { $0.status == .active } }
    var replacedSets: [ScheduleSet] { sets.filter { $0.status == .replaced } }
}

/// Read side of the schedule store (implemented by P5 over the import store).
protocol ScheduleStoreReading: AnyObject {
    var scheduleSnapshot: ScheduleSnapshot { get }
}
