// Memory v2 shared types (docs/memory/MEMORY_SPEC.md §2, §4.4, §5, §6; docs/memory/BUILD_PLAN.md §3).
// Coordinator-owned and frozen for the memory build: a package that needs a change asks the
// coordinator, and BUILD_PLAN.md §3 changes in the same edit. Pure (Foundation only).
//
// Naming: `MemoryItem` (ExperienceTypes.swift) stays the LENS projection (id, exact text, date)
// used by the card validator and the lens. The stored v2 item is `MemoryRecord` (spec §2.2).
// The id the model sees is a short alias `m_xxxx` (spec §4.1), mapped to the record UUID by the
// vault; `MemoryItem.id` carries that alias for v2 items and the server note id for legacy ones.
// Nothing here is hardware-verified. Note text is never logged (lengths only).

import Foundation

// MARK: - Kinds and provenance (§2.1, §2.2)

enum MemoryKind: String, Codable, Sendable, CaseIterable {
    case fact, preference, place
}

/// How the item was written. `.migrated` = one of the old server notes (§12).
enum MemorySource: String, Codable, Sendable {
    case voiceAsked, voiceAgreed, saveThat, lensSave, phoneTyped, phoneEdited, migrated
    /// Patch A2 "remembers everything" (founder, 1 Oct night): extracted after a conversation from the
    /// wearer's own addressed lines, with no confirmation (PATCH_A2_PLAN §2 M2/M3).
    case autoLearned
}

/// Where the deliberate act happened (no audio, no transcript is ever kept).
enum MemoryConsentSurface: String, Codable, Sendable {
    case lens, phone, voiceReadback
}

/// A character range sealed by a phone rule (§2.4). Offsets are in `Character`s of `text`.
struct SealedSpan: Codable, Equatable, Sendable {
    let start: Int
    let end: Int
    /// Rule id for tests: "S-code", "S-account", "S-asked".
    let rule: String
}

/// A precise fix, only on a deliberate place save (§8). S6 is hardware-gated: this round never
/// requests a fix, so `place` stays nil on every record [HW].
struct PlaceFix: Codable, Equatable, Sendable {
    let lat: Double
    let lon: Double
    let horizontalAccuracy: Double
    let floor: Int?
    let capturedAt: Date
    var label: String?
}

/// A name the wearer said (§9). Never a contact import, a face or a voiceprint.
struct MemoryPerson: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    var name: String
    var aliases: [String]
    var relation: String?
    let createdAt: Date
    var updatedAt: Date
}

/// The stored item (§2.2). Plaintext lives only in RAM; on disk and in the backup it is sealed
/// with AES-GCM (Memory/Logic/MemoryCrypto.swift, owner M1).
struct MemoryRecord: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    var kind: MemoryKind
    /// EXACT approved text. Voice <= 300 characters, typed <= 2,000 (MemoryLimits).
    var text: String
    /// Phone-derived conflict key ("locker", "car", "wifi:mum", "person:<uuid>:address"); editable.
    var subject: String?
    var sealedSpans: [SealedSpan]
    /// Lens-first, never proactive, pointer-only when surfaced unasked (§2.4).
    var isPrivate: Bool
    /// `.preference` only; at most `MemoryLimits.pinned` (D2: 3).
    var pinned: Bool
    var personId: UUID?
    var place: PlaceFix?
    let createdAt: Date
    var updatedAt: Date
    /// Migrated notes with no known date: shown "Saved before 1 Oct", never an invented date.
    var dateUnknown: Bool
    /// Time zone identifier at save, for honest local display.
    var timeZone: String
    /// Only an expiry the wearer saw on the card or asked for (§10.2). nil = no expiry.
    var expiresAt: Date?
    var source: MemorySource
    var consentSurface: MemoryConsentSurface
    /// +1 on every edit; sync and the AES-GCM AAD use it.
    var version: Int
    /// Patch A2: the History conversation an `.autoLearned` note came from ("Forget this conversation"
    /// removes the auto notes whose only source it was, D-X1-4). nil for every other source and for
    /// records written by older builds (synthesized decoding reads a missing key as nil).
    var sourceConversation: UUID? = nil
    /// Patch M5 (SPEC §2.1): how an imported `.autoLearned` fact arrived: "share" | "photos" | "files" | "paste" |
    /// "glasses" | "web" | "ical" (`ImportOrigin`). A `String`, not an enum, so a future value never fails a decode.
    /// nil for everything else; an M4 build ignores the key.
    var importOrigin: String? = nil
    /// Patch M5: the `MemoryDocument` (import store) this fact came from.
    var documentId: UUID? = nil
    /// Patch M5 review fix: a fact of a multi-document job that no single document grounds is linked to every
    /// document of the job (`documentId` is the first of them); "Delete and what came from it" removes it only with
    /// the last one. nil for every other record (and for records written before the fix).
    var documentIds: [UUID]? = nil

    /// Every document this fact is linked to.
    var linkedDocumentIds: [UUID] {
        if let ids = documentIds, !ids.isEmpty { return ids }
        return documentId.map { [$0] } ?? []
    }
}

// MARK: - Limits (§2.3)

enum MemoryLimits {
    /// Soft cap; at `itemsNotice` a quiet phone notice, at `items` "Memory full · Tidy up on phone".
    static let items = 2_000
    static let itemsNotice = 1_900
    static let voiceText = 300
    static let typedText = 2_000
    static let persons = 500
    /// D2 (founder 1 Oct): up to 3, each pinned by the wearer.
    static let pinned = 3
    static let clips = 50
    static let backupBlobBytes = 8 * 1024
    /// Proactive (layer R) and recall: at most 3 lines; a time list at most 8.
    static let recallItems = 3
    static let timeListItems = 8
    /// Grounding soft rule (D5, founder 1 Oct): 80 % of the fact's content words.
    static let groundingContentShare = 0.80
    /// Offers (§5.5): 1 unprompted per conversation, 3 per day, 30-day decline suppression.
    static let offersPerConversation = 1
    static let offersPerDay = 3
    static let declineSuppressionDays = 30
    /// Expired items stay in "Expired" on the phone this long (§10.2).
    static let expiredGraceSeconds: Double = 24 * 3600
    /// A place with no expiry phrase (§10.2).
    static let placeDefaultSeconds: Double = 24 * 3600
    // Patch M5 (SPEC §2.3-§2.5).
    /// Live documents in the import store; at the cap a new import is refused "Memory full · Tidy up documents".
    static let documents = 1_000
    /// Active schedule sets (another 20 may sit under "Replaced").
    static let scheduleSetsActive = 20
    /// Entries across active sets (15 chunks of 40).
    static let scheduleEntries = 600
    /// Entries packed per `ScheduleEntryChunk` row.
    static let entriesPerChunk = 40
    /// `DocThumb.jpeg` ceiling (re-encoded at lower quality until it fits; dropped if it cannot).
    static let thumbBytes = 3_072
    /// A document's read text across its `MemoryDocTextPart`s.
    static let docTextChars = 40_000
}

// MARK: - Model-facing results (§4.4)

/// Error codes a memory tool returns to the model (§4.4), plus the phone-side refusals.
enum MemoryToolError: String, Codable, Sendable {
    case lensUnavailable = "lens_unavailable"
    case memoryOff = "memory_off"
    case offRecord = "off_record"
    case memoryLocked = "memory_locked"
    case full
    case duplicate
    case offerLimit = "offer_limit"
    case notFound = "not_found"
    case askToHear = "ask_to_hear"
    case invalidArguments = "invalid_arguments"
    case failed
}

/// How a recalled note may be delivered (unchanged wire values, DiscretionPolicy.swift).
enum MemoryDelivery: String, Codable, Sendable {
    case lensFirst = "lens_first"
    case askFirst = "ask_first"
    case aloudOk = "aloud_ok"
}

// MARK: - Save path (§5.2)

/// One save attempt after the conversation guards (M2) passed or the phone/lens act happened.
struct MemorySaveRequest: Equatable, Sendable {
    var text: String
    /// The model's hint; the vault decides (`place` needs a label or `saveSpot`).
    var kindHint: MemoryKind?
    /// Raw expiry phrase from the model or the wearer ("today", "24h", "week", ISO 8601).
    var expiresPhrase: String?
    /// Alias (`m_xxxx`) of the note this new value replaces, when the model passed `replaces`.
    var replacesAlias: String?
    var saveSpot: Bool = false
    /// The wearer said "privately" / "keep this private" / "secret" (S-asked), or the phone switch.
    var askedPrivate: Bool = false
    /// The model's `private` hint may raise sensitivity, never lower it (§2.4).
    var privateHint: Bool = false
    /// The wording signals a change ("now", "actually", "changed", "moved", "new") (§5.4).
    var signalsChange: Bool = false
    var source: MemorySource
    var surface: MemoryConsentSurface
    /// Patch A2: the conversation an automatic save came from (`MemoryRecord.sourceConversation`).
    var sourceConversation: UUID? = nil
}

/// What a conflicting save needs from the wearer (§5.4, D10).
struct MemoryConflict: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        /// Path A, grounded, change wording: commit as Updated + Undo.
        case changeSignalled
        /// The old note holds more (e.g. a code): "Update this?" with this app-written line,
        /// e.g. "Old note also had a code" (D10, founder 1 Oct: yes).
        case oldHeldMore(note: String)
        /// Any other conflict: "Update this?" offer; Not now saves as new.
        case other
    }
    let existingId: UUID
    let reason: Reason
}

enum MemorySaveOutcome: Equatable, Sendable {
    /// Committed locally (never claimed before the local commit). `replaced` = the old record,
    /// already hidden from recall and held in RAM for the Undo window.
    case saved(MemoryRecord, replaced: MemoryRecord?)
    /// Needs the Update? card; nothing committed yet.
    case needsUpdateConfirmation(proposed: MemoryRecord, conflict: MemoryConflict)
    /// The same normalised text is already saved ("Already saved").
    case duplicate(MemoryRecord)
    case refused(MemoryToolError)
}

// MARK: - Recall (§6.2-§6.4, §8)

struct MemoryRecallQuery: Equatable, Sendable {
    var text: String = ""
    /// An exact alias (`m_xxxx`) from the model.
    var alias: String?
    /// "fact", "preference", "place" or "person" (§4.3).
    var kind: String?
    var person: String?
    var since: Date?
    var until: Date?
    /// "where" questions get the place boost.
    var asksWhere: Bool = false
    /// Build B review fix: false = keyword ranking only (no meaning-only hits). `forget` by text uses it,
    /// so a note is never deleted on a semantic guess (§10.1 "never guess").
    var useEmbeddings: Bool = true
}

struct MemoryRankedHit: Equatable, Sendable {
    let recordId: UUID
    let score: Double
}

struct MemoryRecallResult: Equatable, Sendable {
    /// Best first; at most 3 (8 for a time list).
    var hits: [MemoryRankedHit] = []
    var isTimeList = false
    /// Several people share the name and nothing disambiguates: ask "Which Sam?".
    var ambiguousPeople: [String] = []
    /// Nothing in the asked window but a matching kind exists outside it (§8).
    var latestOutsideWindow: UUID?
    /// Top hit clears tau_show and is >= 1.5x the runner-up (card at tool-call time, §6.4).
    var confident = false
}

// MARK: - Vault state, backup, migration (§3, §12)

enum MemoryVaultState: String, Codable, Sendable {
    /// Flag off or Memory off: nothing loaded, nothing decrypted.
    case off
    /// Phone not unlocked since boot: the key cannot be read (`memory_locked`).
    case locked
    /// Decrypted into RAM and indexed.
    case ready
    /// The store could not be opened or decrypted; nothing was deleted.
    case failed
}

/// D1 (founder 1 Oct): encrypted iCloud Keychain backup, preselected on the migration screen.
enum MemoryBackupMode: String, Codable, Sendable {
    case undecided
    case iCloudKeychain
    case recoveryKey
    case phoneOnly
}

struct MemoryBackupStatus: Equatable, Sendable {
    var mode: MemoryBackupMode = .undecided
    var lastSync: Date?
    var pendingPushes = 0
    /// Server answered `memory_backup_off` / 404 (old server): backup cannot run yet.
    var serverMissing = false
}

enum MemoryMigrationState: Equatable, Sendable {
    /// v2 not switched on, or not started.
    case notStarted
    /// The read-only import copy exists (S4a dark); server notes untouched.
    case importedCopy(count: Int)
    /// Waiting for the wearer's backup choice on the migration screen (§7.2).
    case awaitingChoice(count: Int)
    /// `migrate-out` accepted: the vault is the source of truth.
    case done(at: Date)
    /// Something failed before migrate-out; nothing was deleted, retried on next launch.
    case failed(code: String)
    /// The device token has expired: "Pair again to bring your notes to this phone."
    case needsPairing
}

// MARK: - Backup wire types (§3.5; BUILD_PLAN §3.4)

/// One backup document as the server stores it (§3.1): a random doc id, the AES-GCM blob
/// (base64), the record version and the server's update time; or a tombstone.
struct MemoryBackupDoc: Equatable, Sendable {
    let doc: String
    /// base64 of `nonce || ciphertext || tag`; nil for a tombstone.
    let blob: String?
    let version: Int?
    let updatedAt: Date?
    let deletedAt: Date?
}

struct MemoryBackupPage: Equatable, Sendable {
    let items: [MemoryBackupDoc]
    let next: String?
    /// Set when the owner wiped the backup on the web (§7.5): the phone runs Forget everything.
    let wipedAt: Date?
    let migratedAt: Date?
}

struct MemoryBackupPutResult: Equatable, Sendable {
    let doc: String
    let version: Int
    let updatedAt: Date?
}

// MARK: - Clips: saved AI answers (D9, §3.6)

/// A saved AI answer on the server's "Saved answers" shelf. Plaintext on Aster's server, cap
/// 50, clearly labelled. Never injected, never in recall unless asked for "saved answers".
struct ClipItem: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let title: String
    let text: String
    let savedAt: Date?
}

// MARK: - Transparency (§2.2 UsesLog)

struct MemoryUse: Codable, Equatable, Sendable {
    let recordId: UUID
    let at: Date
    let conversationId: UUID?
}

// MARK: - Pure helpers (implemented: shared by M1, M2, M4)

enum MemoryMasking {
    static let sealedToken = "[sealed]"

    /// `text` with every sealed span replaced by `[sealed]` (§2.4). Out-of-range or overlapping
    /// spans are clamped; adjacent sealed spans collapse into one token.
    static func masked(_ text: String, spans: [SealedSpan]) -> String {
        guard !spans.isEmpty else { return text }
        let chars = Array(text)
        var sealed = [Bool](repeating: false, count: chars.count)
        for span in spans {
            let lo = max(0, min(span.start, chars.count)), hi = max(lo, min(span.end, chars.count))
            for i in lo..<hi { sealed[i] = true }
        }
        var out = ""
        var i = 0
        while i < chars.count {
            if sealed[i] {
                out += sealedToken
                while i < chars.count, sealed[i] { i += 1 }
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    /// The sealed substrings themselves (for the MG2 send-log check and the phone `••••`).
    static func sealedValues(_ text: String, spans: [SealedSpan]) -> [String] {
        let chars = Array(text)
        return spans.compactMap { span in
            let lo = max(0, min(span.start, chars.count)), hi = max(lo, min(span.end, chars.count))
            let value = String(chars[lo..<hi]).trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
    }
}

extension MemoryRecord {
    /// What the model may see on a direct question or explicit recall (§2.4 table).
    var maskedText: String { MemoryMasking.masked(text, spans: sealedSpans) }
    var hasSealedSpan: Bool { !sealedSpans.isEmpty }

    func isExpired(at now: Date) -> Bool { expiresAt.map { $0 <= now } ?? false }
}

// MARK: - Which memory path is live (BUILD_PLAN §2; implemented, coordinator)

/// The existing 5-note server path stays live until migration completes (MEMORY_SPEC §12).
enum MemoryPath: String, Sendable {
    /// Memory switch off: no memory tools, nothing injected.
    case off
    /// Today's server saved notes (`MemoryStore`), `memory:"on"`.
    case legacyNotes
    /// The phone vault is the source of truth, `memory:"v2"`.
    case vault

    static func resolve(memoryEnabled: Bool, flagVault: Bool, flagV2: Bool, migration: MemoryMigrationState) -> MemoryPath {
        guard memoryEnabled else { return .off }
        guard flagVault, flagV2, case .done = migration else { return .legacyNotes }
        return .vault
    }
}
