// MemoryVault: the encrypted phone memory (MEMORY_SPEC §2, §3, §5.2 steps 6-9, §5.4, §6, §7.3,
// §7.4, §10, §12). Signatures: coordinator (frozen, BUILD_PLAN §3.2). Bodies: M1.
// Consumers: M2 (ToolRouter memory tools, context items, lens cards), M4 (Memory screens),
// AppModel (coordinator wiring).
//
// Rules every body keeps:
// - Plaintext only in RAM; dropped on Memory off / Forget everything, NOT on lock (§3.2).
// - "Saved" only after the local commit; the backup push is queued afterwards, never awaited
//   on the turn path (P7). No network call in `recall`/`rank`.
// - Undo held in RAM only; if the app dies inside the window the forget goes ahead (§10.1):
//   the ids of pending forgets (never their text) are kept in UserDefaults and deleted at the
//   next unlock.
// - Nothing here logs note text (lengths and counts only). D7 (founder 1 Oct): NO History scrub.
// - The legacy 5-note path (`Conversation/MemoryStore.swift`) stays live until `migration`
//   is `.done` (`MemoryPath.resolve`). Nothing here touches server notes before `migrate-out`.
// - UserDefaults holds only ids, dates, modes and counters under `aster.memory.v2.*`.
// Pure: Foundation + Combine + CryptoKit. Nothing hardware-verified.
//
// Patch M5 (docs/memory-import-m5/SPEC.md rev 2 §2.1-§2.5, owner P5):
// - A second store, the IMPORT store (`import.sqlite`: documents, thumbnails, document text, schedules), sealed
//   under `MemoryCrypto.importDataKey`. An M4 build never opens it; an M4 pull fails AES-GCM on its backup docs.
// - Forward tolerance: a row that AUTHENTICATES but has no member this build knows (or a value it cannot decode) is
//   kept OPAQUE (not loaded, not deleted, not pushed, counted in `opaqueRowCount`). Only an authentication failure
//   still stops the vault.
// - Pull opens each item with the main key, then the import key, and routes it to the matching store.
// - `409 memory_full` marks the row `backupRefused` (ids in UserDefaults), with no retry loop: refused rows wait
//   until something is deleted (a tombstone reaches the server or arrives in a pull). Never silent:
//   `backupRefusedCount` drives "Backup full · N items only on this phone".
// - Forget everything also destroys the import store and runs `onWipe` (originals, inbox: other owners' hooks).

import Combine
import CryptoKit
import Foundation

/// Phone-side refusals of the editing calls (M4 shows them). Additive to the frozen contract.
enum MemoryVaultRuleError: Error, Equatable, Sendable {
    case notFound
    case notPreference
    /// Already `MemoryLimits.pinned` (D2: 3) pinned preferences.
    case pinnedFull
    case invalidText
    /// A restored second phone is read-only until it is made primary (§3.3).
    case readOnly
    /// Patch M5: `MemoryLimits.documents` reached ("Memory full · Tidy up documents").
    case documentsFull
}

@MainActor
final class MemoryVault: ObservableObject {
    struct Dependencies {
        var keys: MemoryKeyStore
        var store: MemoryBlobStore
        /// nil = phone-only, or no server route yet.
        var backup: MemoryBackupTransport?
        /// HMAC(server secret, workspace) is server-side; the AAD uses the phone's workspace
        /// binding string (the paired session id), so a blob moved to another workspace fails.
        var workspaceBinding: String
        var defaults: UserDefaults = .standard
        var calendar: Calendar = .current
        var now: @MainActor () -> Date = { Date() }
        /// Patch M5: the import store (`MemorySQLiteStore(directory:fileName: importFileName)`). nil = no imports
        /// (an M4-shaped configuration); `attachImportStore` may add it later.
        var importStore: MemoryBlobStore? = nil
    }

    // MARK: Published state (read by M2 / M4)

    @Published private(set) var state: MemoryVaultState = .off
    /// Live records (expired and Undo-hidden ones excluded), newest first.
    @Published private(set) var records: [MemoryRecord] = []
    /// Expired, shown in "Expired (deleted in 24 h)" with Keep / Delete now (§10.2).
    @Published private(set) var expired: [MemoryRecord] = []
    @Published private(set) var persons: [MemoryPerson] = []
    @Published private(set) var backup = MemoryBackupStatus()
    @Published private(set) var migration: MemoryMigrationState = .notStarted
    /// Additive (M1): a restored second phone is read-only until `makePrimary()` (§3.3, F13).
    @Published private(set) var readOnly = false
    /// Additive (M1): a recovery key generated inside `runMigration(…, backup: .recoveryKey)`, to
    /// show ONCE (M4), then `recoveryKeyShown()`. `setBackup` returns its key directly.
    @Published private(set) var recoveryKeyToShow: String?
    /// Additive (integration): Forget everything's 30 s Undo window is open (§7.3). Every note is
    /// hidden; the data is still held until `forgetEverything()` or `undoForgetEverything()`.
    @Published private(set) var forgetEverythingPending = false
    /// Additive (integration): the workspace's notes moved to a phone and this phone has no vault:
    /// the Memory tab offers "Restore from backup" (recovery key, or the iCloud Keychain copy).
    @Published private(set) var restoreAvailable = false
    /// Review fix: the §9 "Which person?" list, recomputed when notes or people change (never on a
    /// UI timer), without the notes the wearer chose to leave unlinked.
    @Published private(set) var personFixups: [MemoryPersonFixupItem] = []
    /// Build A voice memos (docs/BUILD_A_PLAN.md §3.2; owner M), newest first. Stored encrypted like
    /// every record; read by the phone (owner U) and searched by `recall` (owner M).
    @Published private(set) var memos: [VoiceMemo] = []
    /// Patch M5: live imported documents (import store), newest first.
    @Published private(set) var documents: [MemoryDocument] = []
    /// Patch M5: every schedule set (active, replaced, archived) with its entries (`ScheduleStoreReading`).
    @Published private(set) var scheduleSnapshot = ScheduleSnapshot()
    /// Patch M5: rows that authenticated but this build cannot read (SPEC §2.1 rule 3), both stores. Diagnostics.
    @Published private(set) var opaqueRowCount = 0
    /// Patch M5: rows the server refused with `409 memory_full` ("Backup full · N items only on this phone").
    @Published private(set) var backupRefusedCount = 0

    /// Saves (or replaces by id) a memo: a head row (title, summary, to-dos, levels) plus the
    /// transcript split over rows that each fit the 8 KB backup blob. Encrypted like every row and
    /// queued for the backup like a note (owner M). `memo.id` must be a UUID string.
    func saveMemo(_ memo: VoiceMemo) throws {
        guard state == .ready else { throw state == .locked ? MemoryVaultError.locked : MemoryVaultError.storeUnavailable }
        guard !readOnly else { throw MemoryVaultRuleError.readOnly }
        guard !forgetEverythingPending else { throw MemoryVaultError.storeUnavailable }
        guard let rowId = UUID(uuidString: memo.id) else { throw MemoryVaultRuleError.invalidText }
        let isNew = memoHeads[rowId] == nil
        if isNew, memoHeads.count >= Self.maxMemos { throw MemoryVaultError.tooLarge }
        let t = max(now, memo.createdAt)
        let oldParts = memoHeads[rowId]?.partIds ?? []
        var partIds: [UUID] = []
        for (index, text) in MemoTranscriptPart.slices(String(memo.transcript.prefix(MemoLimits.maxTranscriptChars))).enumerated() {
            let part = MemoTranscriptPart(id: UUID(), memoId: memo.id, index: index, text: text, updatedAt: t)
            try write(MemoryEnvelope(memoPart: part), id: part.id, version: 1, updatedAt: t)
            memoParts[part.id] = part
            partIds.append(part.id)
        }
        var head = memo
        head.transcript = ""
        let stored = MemoStoredHead(memo: head, partIds: partIds, updatedAt: t)
        let version = (rows[rowId]?.version ?? 0) + 1
        try write(MemoryEnvelope(memo: stored), id: rowId, version: version, updatedAt: t)
        memoHeads[rowId] = stored
        // A replaced transcript's old slices go (tombstoned on the backup like any row).
        for old in oldParts where !partIds.contains(old) { hardDelete(old) }
        publish()
        schedulePush()
    }

    /// Deletes a memo and its transcript rows (phone only; no Undo window: the phone asks first).
    func deleteMemo(id: String) throws {
        guard state == .ready else { throw MemoryVaultError.locked }
        guard !readOnly else { throw MemoryVaultRuleError.readOnly }
        guard let rowId = UUID(uuidString: id), let head = memoHeads[rowId] else { throw MemoryVaultRuleError.notFound }
        for part in head.partIds { hardDelete(part) }
        // Slices a pull delivered without their head (or from an older save) go too.
        for (partId, part) in memoParts where part.memoId == id { hardDelete(partId) }
        hardDelete(rowId)
        publish()
        schedulePush()
    }

    /// The memo with this id (transcript joined), if stored.
    func memo(id: String) -> VoiceMemo? { memos.first { $0.id == id } }

    /// At most this many memos (each is a head row plus up to 7 transcript rows; the backup holds
    /// 2,500 documents per workspace). [M]
    static let maxMemos = 150

    /// Called after Forget everything (local or a web wipe seen on next contact), so other
    /// owners can clear their phone-only state (M2: OfferBook declines, used-this-conversation set).
    var onWipe: [@MainActor () -> Void] = []
    /// Patch A2: the wearer forgot a note (voice, lens or phone). The automatic learner tombstones its
    /// text so the same lines never re-create it (PATCH_A2_PLAN §2 M3). `onUndoForget` reverses it.
    var onForget: [@MainActor (MemoryRecord) -> Void] = []
    var onUndoForget: [@MainActor (MemoryRecord) -> Void] = []
    /// The memory master key changed under an open store (restore adopted the iCloud Keychain copy): other
    /// owners sealed with a key derived from it (the conversation archive) re-seal now.
    var onKeyChanged: [@MainActor () -> Void] = []
    /// Patch M5: the import store changed (a document, thumb, text or schedule row was written or deleted, locally
    /// or by a pull). `UpcomingSource` (P3) and the Memory page (P2) refresh from here. Also run by `lockDown` (Memory off,
    /// and Forget everything's wipe), once what they read is empty.
    var onImportChanged: [@MainActor () -> Void] = []
    /// Patch M5: a document was deleted (its original goes too: `MemoryDocStore`, app-only, owner P5).
    var onDocumentDeleted: [@MainActor (UUID) -> Void] = []

    private var deps: Dependencies?
    private(set) var shortIds = MemoryShortIds()
    /// Build B (O): bge-small note vectors (RAM only, from `maskedText`), used by `recall` when an
    /// embedder is set (`flagMemoryEmbeddings`, AppModel+Memory). Rebuilt on every publish.
    let embeddings = MemoryEmbeddingCache()

    // RAM only.
    private var dataKey: SymmetricKey?
    private var rows: [UUID: MemoryBlobRow] = [:]
    /// Every decrypted record, including expired and Undo-hidden ones.
    private var all: [UUID: MemoryRecord] = [:]
    private var personsById: [UUID: MemoryPerson] = [:]
    /// Voice memo rows (owner M), decrypted like records.
    private var memoHeads: [UUID: MemoStoredHead] = [:]
    private var memoParts: [UUID: MemoTranscriptPart] = [:]
    private var meta = MemoryVaultMeta()
    private var hidden: Set<UUID> = []
    private var pending: [UUID: MemoryPendingForget] = [:]
    /// New record id -> the pending-forget token of the record it replaced (Undo of an update).
    private var replacedBy: [UUID: UUID] = [:]
    /// Persons proposed by a save that is not committed yet (Update? card).
    private var pendingPersons: [UUID: MemoryPerson] = [:]
    /// Record id -> person created by that save (deleted again on Undo if unused).
    private var personCreatedBy: [UUID: UUID] = [:]
    private var usesLog: [UUID: [MemoryUse]] = [:]
    private var syncing = false
    private var pushInFlight: Task<Bool, Never>?
    /// Bumped by every local wipe (review fix): a pull or push suspended across Forget everything
    /// sees a new generation when it resumes and stops, so old notes never reach the fresh vault.
    private var wipeGeneration = 0
    /// The last `pull()` stopped on a transport error (a restore must not finish on it).
    private var lastPullFailed: String?

    // Patch M5 import store (RAM only, like the main store's plaintext).
    private var importStore: MemoryBlobStore?
    private var importKey: SymmetricKey?
    /// Key of the encrypted originals (`MemoryDocStore`), held while the vault is ready.
    private(set) var docsKey: SymmetricKey?
    private var importRows: [UUID: MemoryBlobRow] = [:]
    private var importDocs: [UUID: MemoryDocument] = [:]
    private var importThumbs: [UUID: DocThumb] = [:]
    private var importTextParts: [UUID: MemoryDocTextPart] = [:]
    private var importSets: [UUID: ScheduleSet] = [:]
    private var importChunks: [UUID: ScheduleEntryChunk] = [:]
    /// Authenticated rows this build cannot read: kept on disk, never loaded, never pushed (SPEC §2.1 rule 3).
    private var opaqueMain: [UUID: MemoryBlobRow] = [:]
    private var opaqueImport: [UUID: MemoryBlobRow] = [:]
    private let scheduleBox = ScheduleSnapshotBox()

    init() {}

    /// Wires the dependencies (AppModel at launch, tests with fakes). Does not unlock.
    func configure(_ dependencies: Dependencies) {
        deps = dependencies
        if let store = dependencies.importStore { importStore = store }
        loadPersisted()
    }

    /// Additive (M1): AppModel configures once.
    var isConfigured: Bool { deps != nil }
    /// Additive (M1): AppModel refreshes the transport's API after a base-URL change.
    var backupTransport: MemoryBackupTransport? { deps?.backup }

    // MARK: Lifecycle

    /// Reads MK, decrypts every row into RAM, builds the index and short ids. `.locked` before
    /// first unlock; `.failed` if a row fails authentication (nothing deleted).
    func unlock() async {
        guard let deps, state != .ready else { return }
        let masterKey: Data
        do {
            masterKey = try deps.keys.loadOrCreateMasterKey()
        } catch MemoryVaultError.locked {
            state = .locked
            return
        } catch {
            state = .failed
            return
        }
        if pendingForgetAll && !forgetEverythingPending {
            // Forget everything's Undo window was cut short by the app dying: it goes ahead now
            // (the same rule as a single forget, §10.1), then a fresh, empty vault unlocks.
            // Review fix: only a PREVIOUS process's window; a lock and unlock inside this
            // process's window (Memory switched off and on) keeps the window and its Undo.
            completeForgetEverythingLocally()
            await unlock()
            if state == .ready, backup.mode == .iCloudKeychain { try? deps.keys.setSyncedCopy(true) }
            return
        }
        guard let key = try? MemoryCrypto.dataKey(masterKey: masterKey), let stored = try? deps.store.allRows() else {
            state = .failed
            return
        }
        var newOpaque: [UUID: MemoryBlobRow] = [:]
        var newRows: [UUID: MemoryBlobRow] = [:]
        var newRecords: [UUID: MemoryRecord] = [:]
        var newPersons: [UUID: MemoryPerson] = [:]
        var newMemoHeads: [UUID: MemoStoredHead] = [:]
        var newMemoParts: [UUID: MemoTranscriptPart] = [:]
        var newMeta = MemoryVaultMeta()
        for row in stored {
            guard let opened = try? MemoryCrypto.openTolerant(row.blob, id: row.id, version: row.version,
                                                              binding: deps.workspaceBinding, key: key) else {
                // Swapped, replayed or corrupt: stop, delete nothing (§3.2).
                state = .failed
                return
            }
            guard case .envelope(let envelope) = opened else {
                // Patch M5 (SPEC §2.1 rule 3): authenticated, written by a later build: kept, not loaded.
                newOpaque[row.id] = row
                continue
            }
            newRows[row.id] = row
            if let record = envelope.record { newRecords[record.id] = record }
            if let person = envelope.person { newPersons[person.id] = person }
            if let head = envelope.memo { newMemoHeads[row.id] = head }
            if let part = envelope.memoPart { newMemoParts[part.id] = part }
            if let m = envelope.meta { newMeta = m }
        }
        // Patch M5: the import store opens under its own key; an authentication failure there stops the vault too.
        let importKey = try? MemoryCrypto.importDataKey(masterKey: masterKey)
        guard let loaded = loadImportRows(key: importKey, binding: deps.workspaceBinding) else {
            state = .failed
            return
        }
        dataKey = key
        self.importKey = importKey
        docsKey = try? MemoryCrypto.docsDataKey(masterKey: masterKey)
        opaqueMain = newOpaque
        applyLoadedImport(loaded)
        rows = newRows
        all = newRecords
        personsById = newPersons
        memoHeads = newMemoHeads
        memoParts = newMemoParts
        meta = newMeta
        hidden = []
        pending = [:]
        replacedBy = [:]
        shortIds.removeAll()
        if epoch == nil { epoch = now }
        state = .ready
        // A forget whose Undo window was cut short by the app dying goes ahead (§10.1).
        for id in persistedPendingForgets { hardDelete(id) }
        persistedPendingForgets = []
        sweepExpired()
        sweepReplacedSets()
        publish()
    }

    /// Memory off: drop plaintext and the index from RAM, then tell the import owners. Files and keys stay.
    func lockDown() {
        records = []
        expired = []
        persons = []
        personFixups = []
        shortIds.removeAll()
        state = .off
        dataKey = nil
        rows = [:]
        all = [:]
        personsById = [:]
        memoHeads = [:]
        memoParts = [:]
        memos = []
        meta = MemoryVaultMeta()
        hidden = []
        embeddings.clear()
        // Patch M5: import plaintext and keys leave RAM too.
        importKey = nil
        docsKey = nil
        importRows = [:]
        importDocs = [:]
        importThumbs = [:]
        importTextParts = [:]
        importSets = [:]
        importChunks = [:]
        opaqueMain = [:]
        opaqueImport = [:]
        documents = []
        scheduleSnapshot = ScheduleSnapshot()
        // Landing fix (leave-now, 26 Oct): the readers' copy goes too, at Memory off and at Forget everything (whose wipe
        // runs this). `publishImport` refreshes the box only when the snapshot changes, and it is already empty here, so
        // the unlock after a wipe never reached it: UpcomingSource (the lens list, the schedule line, leave-now's
        // timetable trips) kept the deleted timetable until a relaunch.
        scheduleBox.set(ScheduleSnapshot())
        opaqueRowCount = 0
        // Pending forgets keep their persisted ids and go ahead at the next unlock.
        pending = [:]
        replacedBy = [:]
        pendingPersons = [:]
        recoveryKeyToShow = nil
        // Landing fix (leave-now, 26 Oct, the final check): the import owners are told, as `importChanged` tells them, once
        // what they read is empty: UpcomingSource's lens list and the Memory page (AppModel+M5), and Time to leave, which
        // checks again (AppModel+Leave's poke, debounced 1 s) and so plans and alerts nothing from the timetable. Before,
        // Memory off and Forget everything (whose wipe runs this) told none of them: the lens list kept the classes until
        // its next publish (up to 5 min), and a class's leave alert stayed pending until the next check (up to 15 min).
        for hook in onImportChanged { hook() }
    }

    // MARK: Read (no network, P7)

    func record(id: UUID) -> MemoryRecord? { records.first { $0.id == id } }

    /// Every decrypted record matching `filter`, including expired ones, Undo-hidden ones and those hidden by
    /// Forget everything's Undo window (`records` shows none of them).
    func allRecords(where filter: (MemoryRecord) -> Bool) -> [MemoryRecord] { all.values.filter(filter) }

    func record(alias: String) -> MemoryRecord? { shortIds.id(for: alias).flatMap(record(id:)) }

    /// The `m_xxxx` alias the model sees for this record (§4.1).
    func alias(for id: UUID) -> String { shortIds.alias(for: id) }

    /// Ranks live, unexpired records (§6.2). `confident` per §6.4 (tau_show unmeasured: false
    /// until M1 sets a constant tagged [M]).
    func recall(_ query: MemoryRecallQuery) -> MemoryRecallResult {
        guard state == .ready else { return MemoryRecallResult() }
        if let alias = query.alias?.trimmingCharacters(in: .whitespaces), !alias.isEmpty {
            guard let hit = record(alias: alias) else { return MemoryRecallResult() }
            return MemoryRecallResult(hits: [MemoryRankedHit(recordId: hit.id, score: 1)])
        }
        let vectors = query.useEmbeddings ? embeddings.rankVectors(query: query.text, records: records) : nil
        return MemoryIndex(records: records, persons: persons, vectors: vectors).rank(query, now: now, calendar: calendar)
    }

    /// Build B (O): turns the bge-small hybrid on (an embedder) or off (nil); vectors for the live
    /// notes are built in the background straight away when the vault is ready.
    func setEmbedder(_ embedder: (any MemoryTextEmbedder & Sendable)?) {
        embeddings.setEmbedder(embedder)
        if state == .ready { embeddings.refresh(records: records) }
    }

    /// Pinned preferences, at most `MemoryLimits.pinned` (layer P, §6.1).
    func pinned() -> [MemoryRecord] {
        Array(records.filter { $0.pinned && $0.kind == .preference }.prefix(MemoryLimits.pinned))
    }

    /// The lens projection (exact text, real values; §2.4 table "Lens: real text").
    func lensItem(_ record: MemoryRecord) -> MemoryItem {
        MemoryItem(id: alias(for: record.id), fact: record.text, savedAt: record.dateUnknown ? nil : record.createdAt)
    }

    /// Review fix (§9): the person a save created ("New person: Sam Patel" on the Saved card).
    func createdPerson(forRecord id: UUID) -> MemoryPerson? { personCreatedBy[id].flatMap { personsById[$0] } }

    /// Additive (M1): the person a record is linked to.
    func person(id: UUID?) -> MemoryPerson? { id.flatMap { personsById[$0] } }

    // MARK: Write (after M2's guards, or a phone/lens act)

    /// §5.2 steps 6-9: seal + classify, validate kind, conflict check, duplicate, commit locally,
    /// then queue the backup push. Returns `.refused(.memoryLocked)` / `.refused(.full)` etc.
    func save(_ request: MemorySaveRequest) async -> MemorySaveOutcome {
        await save(request, importOrigin: nil, documentId: nil)
    }

    /// Patch M5 (SPEC §3.5 step 7): an imported fact, `.autoLearned` with `importOrigin` and `documentId`, sealed
    /// with the imported-text rules (`MemorySealer.sealImported`). Same guards, duplicates and conflicts as `save`.
    /// Review fix: refused (`.failed`) when a document it names is no longer stored (deleted, or wiped by Forget
    /// everything while the read was in flight). `linkedDocumentIds` (2+ ids): a fact no single document grounds.
    func saveImported(_ request: MemorySaveRequest, importOrigin: String, documentId: UUID?,
                      linkedDocumentIds: [UUID]? = nil) async -> MemorySaveOutcome {
        await save(request, importOrigin: importOrigin, documentId: documentId, linkedDocumentIds: linkedDocumentIds)
    }

    /// True when every document id is a live document (nil / empty: nothing to check).
    func documentsLive(_ ids: [UUID]) -> Bool { ids.allSatisfy { importDocs[$0] != nil } }

    private func save(_ request: MemorySaveRequest, importOrigin: String?, documentId: UUID?,
                      linkedDocumentIds: [UUID]? = nil) async -> MemorySaveOutcome {
        if let refusal = writeRefusal() { return .refused(refusal) }
        let linked = (linkedDocumentIds ?? []).count > 1 ? linkedDocumentIds : nil
        if !documentsLive((documentId.map { [$0] } ?? []) + (linked ?? [])) { return .refused(.failed) }
        let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = Self.isVoice(request.source) ? MemoryLimits.voiceText : MemoryLimits.typedText
        guard !text.isEmpty, text.count <= limit || request.source == .migrated else { return .refused(.invalidArguments) }
        let kind: MemoryKind = request.saveSpot ? .place : (request.kindHint ?? .fact)
        guard all.count < MemoryLimits.items else { return .refused(.full) }

        let t = now
        var personId: UUID?
        let known = MemoryPeople.mentioned(in: text, persons: Array(personsById.values))
        let named = MemoryPeople.possessiveNames(in: text).first
        // A full name the wearer said that no known person carries ("Sam Okafor's…" while only
        // Sam Patel is known) is a new person, not the known one who shares the first name.
        let newFullName = named.map { name in
            name.contains(" ") && !known.contains { MemoryText.aliases(of: $0).contains(name.lowercased()) }
        } ?? false
        if known.count == 1, !newFullName {
            personId = known[0].id
        } else if known.isEmpty || newFullName, let name = named, personsById.count < MemoryLimits.persons {
            let person = Self.newPerson(name: name, at: t)
            pendingPersons[person.id] = person
            personId = person.id
        }
        // Ambiguous ("Sam" with two Sams): saved unlinked; "Which Sam?" is asked on the phone later (§9).
        let spans = importOrigin != nil && !request.askedPrivate
            ? MemorySealer.sealImported(text) : MemorySealer.seal(text, askedPrivate: request.askedPrivate)
        let proposed = MemoryRecord(
            id: UUID(), kind: kind, text: text,
            subject: MemoryConflicts.subject(for: text, kind: kind, personId: personId),
            sealedSpans: spans,
            isPrivate: MemorySealer.isPrivate(text, spans: spans, privateHint: request.privateHint || request.askedPrivate,
                                              personLinked: personId != nil),
            pinned: false, personId: personId, place: nil, createdAt: t, updatedAt: t, dateUnknown: false,
            timeZone: calendar.timeZone.identifier,
            expiresAt: MemoryTimeParser.expiry(phrase: request.expiresPhrase, kind: kind, now: t, calendar: calendar),
            source: request.source, consentSurface: request.surface, version: 1,
            sourceConversation: request.sourceConversation, importOrigin: importOrigin, documentId: documentId,
            documentIds: linked)

        let live = records
        let replaces = request.replacesAlias.flatMap { shortIds.id(for: $0) }
        let key = MemoryConflicts.normalisedKey(text)
        if let conflict = MemoryConflicts.detect(proposed, among: live, replaces: replaces, signalsChange: request.signalsChange) {
            if let existing = all[conflict.existingId], MemoryConflicts.normalisedKey(existing.text) == key {
                if let pid = personId { pendingPersons[pid] = nil }
                return .duplicate(existing)
            }
            if conflict.reason == .changeSignalled {
                return await confirmUpdate(proposed: proposed, replacing: conflict.existingId)
            }
            return .needsUpdateConfirmation(proposed: proposed, conflict: conflict)
        }
        if let existing = live.first(where: { MemoryConflicts.normalisedKey($0.text) == key }) {
            if let pid = personId { pendingPersons[pid] = nil }
            return .duplicate(existing)
        }
        do {
            try commit(proposed)
        } catch {
            return .refused(.failed)
        }
        return .saved(proposed, replaced: nil)
    }

    /// Additive (M1): the wearer chose *Not now* on an "Update this?" card, or said "save it as a
    /// new one" (§5.4): commit `proposed` as a new note and keep the old one.
    func commitAsNew(_ proposed: MemoryRecord) async -> MemorySaveOutcome {
        if let refusal = writeRefusal() { return .refused(refusal) }
        if !documentsLive(proposed.linkedDocumentIds) { return .refused(.failed) }
        guard all.count < MemoryLimits.items else { return .refused(.full) }
        if let existing = records.first(where: { MemoryConflicts.normalisedKey($0.text) == MemoryConflicts.normalisedKey(proposed.text) }) {
            return .duplicate(existing)
        }
        do {
            try commit(proposed)
        } catch {
            return .refused(.failed)
        }
        return .saved(proposed, replaced: nil)
    }

    /// The wearer chose Update on an "Update this?" card: commit `proposed`, hide `existingId`
    /// at once and hold it in RAM for the Undo window (§5.4).
    func confirmUpdate(proposed: MemoryRecord, replacing existingId: UUID) async -> MemorySaveOutcome {
        if let refusal = writeRefusal() { return .refused(refusal) }
        if !documentsLive(proposed.linkedDocumentIds) { return .refused(.failed) }
        do {
            try commit(proposed)
        } catch {
            return .refused(.failed)
        }
        guard let old = all[existingId], !hidden.contains(existingId), existingId != proposed.id else {
            return .saved(proposed, replaced: nil)
        }
        let forget = MemoryPendingForget(token: UUID(), record: old, at: now)
        pending[forget.token] = forget
        hidden.insert(old.id)
        persistedPendingForgets.insert(old.id)
        replacedBy[proposed.id] = forget.token
        publish()
        return .saved(proposed, replaced: old)
    }

    /// Undo of a save or an update: deletes the new record and restores the replaced one in one step.
    @discardableResult
    func undoSave(id: UUID) async -> Bool {
        guard state == .ready, all[id] != nil else { return false }
        hardDelete(id)
        if let token = replacedBy.removeValue(forKey: id) { _ = undoForget(token) }
        if let personId = personCreatedBy.removeValue(forKey: id), !all.values.contains(where: { $0.personId == personId }) {
            hardDelete(personId)
        }
        publish()
        schedulePush()
        return true
    }

    /// Phone Edit: re-runs sealing/private/subject, bumps `version`, source `.phoneEdited`.
    func edit(id: UUID, text: String) async throws -> MemoryRecord {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= MemoryLimits.typedText else { throw MemoryVaultRuleError.invalidText }
        return try mutate(id) { record in
            let askedPrivate = record.sealedSpans.contains { $0.rule == "S-asked" }
            let spans = MemorySealer.seal(trimmed, askedPrivate: askedPrivate)
            record.text = trimmed
            record.sealedSpans = spans
            // Sensitivity can be raised by the rules, never silently lowered by an edit.
            record.isPrivate = record.isPrivate || MemorySealer.isPrivate(trimmed, spans: spans, privateHint: false,
                                                                          personLinked: record.personId != nil)
            record.subject = MemoryConflicts.subject(for: trimmed, kind: record.kind, personId: record.personId)
            record.source = .phoneEdited
            record.consentSurface = .phone
        }
    }

    func setPinned(id: UUID, _ pinned: Bool) async throws {
        guard let record = all[id] else { throw MemoryVaultRuleError.notFound }
        guard record.kind == .preference else { throw MemoryVaultRuleError.notPreference }
        if pinned, !record.pinned, records.filter({ $0.pinned && $0.kind == .preference }).count >= MemoryLimits.pinned {
            throw MemoryVaultRuleError.pinnedFull
        }
        guard record.pinned != pinned else { return }
        _ = try mutate(id) { $0.pinned = pinned }
    }

    /// Phone "Private" / "Private + seal" switches (sealing can be raised, never silently lowered).
    func setPrivate(id: UUID, _ isPrivate: Bool, sealWhole: Bool) async throws {
        _ = try mutate(id) { record in
            if sealWhole {
                record.sealedSpans = MemorySealer.seal(record.text, askedPrivate: true)
                record.isPrivate = true
            } else if isPrivate {
                record.isPrivate = true
            } else {
                // A deliberate switch: drop the whole-text seal; rule seals stay, and a sealed
                // note stays private.
                record.sealedSpans = MemorySealer.seal(record.text, askedPrivate: false)
                record.isPrivate = !record.sealedSpans.isEmpty
            }
        }
    }

    /// Review fix: "Hide it all from Aster's model" can be turned off again. On: the whole note is
    /// sealed (S-asked) and private. Off: only the rule seals stay (codes, account numbers); the
    /// note stays private until the wearer turns Private off.
    func setHiddenFromModel(id: UUID, _ hidden: Bool) async throws {
        _ = try mutate(id) { record in
            record.sealedSpans = MemorySealer.seal(record.text, askedPrivate: hidden)
            record.isPrivate = true
        }
    }

    func setExpiry(id: UUID, _ date: Date?) async throws {
        _ = try mutate(id) { $0.expiresAt = date }
    }

    /// Additive (integration): the phone changes a note's kind (item detail, the migration sort
    /// screen, §7.1-§7.2). A note that stops being a preference loses its pin; the conflict subject
    /// is derived again. No expiry is added (only expiries the wearer saw, §10.2).
    func setKind(id: UUID, _ kind: MemoryKind) async throws {
        guard let record = all[id] else { throw MemoryVaultRuleError.notFound }
        guard record.kind != kind else { return }
        _ = try mutate(id) { r in
            r.kind = kind
            if kind != .preference { r.pinned = false }
            r.subject = MemoryConflicts.subject(for: r.text, kind: kind, personId: r.personId)
        }
    }

    /// Additive (integration): link a note to a person the wearer already named, or unlink it (nil).
    /// This is the phone-side "Which Sam?" fix-up (§9): never asked on the lens mid-conversation.
    /// Linking can raise privacy (a person's health, money or address), never lower it.
    func setPerson(id: UUID, personId: UUID?) async throws {
        if let personId, personsById[personId] == nil { throw MemoryVaultRuleError.notFound }
        guard let record = all[id] else { throw MemoryVaultRuleError.notFound }
        guard record.personId != personId else { return }
        _ = try mutate(id) { r in
            r.personId = personId
            r.subject = MemoryConflicts.subject(for: r.text, kind: r.kind, personId: personId)
            r.isPrivate = r.isPrivate || MemorySealer.isPrivate(r.text, spans: r.sealedSpans, privateHint: false,
                                                                personLinked: personId != nil)
        }
    }

    /// Additive (integration): notes that name a known person's first name or alias but are not
    /// linked because more than one person matches ("Sam" with two Sams, §9). Ids, newest first.
    /// Review fix: cached (`personFixups`); notes the wearer left unlinked are not listed again.
    func ambiguousPersonNotes() -> [(record: MemoryRecord, candidates: [MemoryPerson])] {
        personFixups.map { ($0.record, $0.candidates) }
    }

    /// Review fix (§9): "Leave unlinked" on a "Which person?" row. Stored per note (ids only).
    func dismissPersonFixup(id: UUID) {
        var dismissed = dismissedFixups
        dismissed.insert(id)
        dismissedFixups = dismissed
        publish()
    }

    private func computePersonFixups() -> [MemoryPersonFixupItem] {
        let people = Array(personsById.values)
        guard people.count > 1 else { return [] }
        let dismissed = dismissedFixups
        return records.compactMap { r in
            guard r.personId == nil, !dismissed.contains(r.id) else { return nil }
            let matches = MemoryPeople.mentioned(in: r.text, persons: people)
            return matches.count > 1 ? MemoryPersonFixupItem(record: r, candidates: matches.sorted { $0.name < $1.name }) : nil
        }
    }

    /// Review fix: a restored read-only phone (the conversation shows its own refusal).
    var isReadOnlyPhone: Bool { readOnly }

    /// Hides the record from recall at once; the delete (store, backup doc, tombstone) happens
    /// at `commitPendingForgets` after the Undo window.
    func forget(id: UUID) -> MemoryPendingForget? {
        guard state == .ready, !readOnly, !forgetEverythingPending, let record = all[id], !hidden.contains(id) else { return nil }
        let forget = MemoryPendingForget(token: UUID(), record: record, at: now)
        pending[forget.token] = forget
        hidden.insert(id)
        persistedPendingForgets.insert(id)
        publish()
        for hook in onForget { hook(record) }
        return forget
    }

    func undoForget(_ token: UUID) -> Bool {
        guard let forget = pending.removeValue(forKey: token) else { return false }
        hidden.remove(forget.record.id)
        persistedPendingForgets.remove(forget.record.id)
        publish()
        // An update's Undo restores the replaced note through here too; un-tombstoning it is harmless.
        for hook in onUndoForget { hook(forget.record) }
        return true
    }

    /// Deletes forgets whose Undo window ended (the caller passes the window from settings).
    func commitPendingForgets(undoWindow: Double) async {
        guard state == .ready else { return }
        let t = now
        for forget in pending.values where t.timeIntervalSince(forget.at) >= undoWindow {
            pending[forget.token] = nil
            replacedBy = replacedBy.filter { $0.value != forget.token }
            hardDelete(forget.record.id)
        }
        sweepExpired()
        publish()
        schedulePush()
    }

    /// Expired items: Keep (clears the expiry) or Delete now (like a forget, no Undo).
    func keepExpired(id: UUID) async throws {
        _ = try mutate(id) { $0.expiresAt = nil }
    }

    func deleteExpired(id: UUID) async throws {
        guard state == .ready else { throw MemoryVaultError.locked }
        guard !readOnly else { throw MemoryVaultRuleError.readOnly }
        guard all[id] != nil else { throw MemoryVaultRuleError.notFound }
        hardDelete(id)
        publish()
        schedulePush()
    }

    /// Additive (integration, §7.3): opens Forget everything's Undo window. Every note and person
    /// is hidden at once (recall, lens, Memory tab); the data stays held until
    /// `forgetEverything()` (the window ended) or `undoForgetEverything()`. Writes are refused
    /// while it is open. If the app dies inside the window, the wipe goes ahead at the next
    /// unlock (only a flag is persisted, never text).
    /// Wipe fixes (the skeptic's should-fix): the import store is hidden too (documents, the timetable and the readers'
    /// copy, `publishImport`), and its owners are told at once (UpcomingSource's lens list, schedule tool and Schedule:
    /// line; the Memory page; Time to leave). Before, they kept serving the classes inside the window.
    @discardableResult
    func beginForgetEverything() -> Bool {
        guard state == .ready, !readOnly, !forgetEverythingPending else { return false }
        forgetEverythingPending = true
        pendingForgetAll = true
        publish()
        for hook in onImportChanged { hook() }
        return true
    }

    /// Undo inside the window: everything comes back exactly as it was (nothing was deleted), and the import owners are
    /// told that the documents and the timetable are back.
    @discardableResult
    func undoForgetEverything() -> Bool {
        guard forgetEverythingPending else { return false }
        forgetEverythingPending = false
        pendingForgetAll = false
        publish()
        for hook in onImportChanged { hook() }
        return true
    }

    /// §7.3: delete the store files, destroy MK and its synced copy, wipe the backup collection,
    /// clear UsesLog and the offer book (via `onWipe`). D7: History is NOT scrubbed.
    /// The 30 s Undo banner is the caller's (M4): this call is final. A backup wipe that cannot
    /// reach the server is queued and retried at the next sync; local data is gone either way.
    func forgetEverything() async throws {
        guard let deps else { throw MemoryVaultError.storeUnavailable }
        // Review fix: fence in-flight sync first. A new generation stops a suspended pull or push
        // at its next resume; a backup put already on the wire finishes BEFORE the server wipe.
        wipeGeneration += 1
        if let running = pushInFlight { _ = await running.value }
        forgetEverythingPending = false
        pendingForgetAll = false
        let localError = wipeLocal()
        if case .done = migration, let transport = deps.backup {
            do {
                let at = try await transport.wipe()
                lastSeenWipe = at ?? now
                pendingRemoteWipe = false
            } catch MemoryVaultError.server(let code) where Self.routeMissing(code) {
                pendingRemoteWipe = false
            } catch {
                pendingRemoteWipe = true
            }
        }
        await unlock()
        if backup.mode == .iCloudKeychain { try? deps.keys.setSyncedCopy(true) }
        if let localError { throw localError }
    }

    // MARK: Transparency (§2.2 UsesLog, never synced)

    func noteUse(ids: [UUID], conversationId: UUID?) {
        let t = now
        for id in ids where all[id] != nil {
            var log = usesLog[id] ?? []
            log.append(MemoryUse(recordId: id, at: t, conversationId: conversationId))
            usesLog[id] = Array(log.suffix(20))
        }
        persistUses()
    }

    func uses(of id: UUID) -> [MemoryUse] { usesLog[id] ?? [] }

    // MARK: Export (§7.4)

    func export() throws -> MemoryExportBundle {
        guard state == .ready else { throw MemoryVaultError.locked }
        // Wipe fixes (the skeptic's should-fix): nothing Forget everything's Undo window hides is exported (every note is in
        // `all`, and the Memory page's Export stayed on while documents were listed).
        guard !forgetEverythingPending else { throw MemoryVaultError.storeUnavailable }
        let items = all.values.filter { !hidden.contains($0.id) }.sorted { $0.createdAt < $1.createdAt }
        let people = personsById.values.sorted { $0.name < $1.name }
        struct ExportedDocument: Encodable {
            let document: MemoryDocument
            /// The read text (sealed spans already masked).
            let text: String
        }
        struct ExportedSchedule: Encodable {
            let set: ScheduleSet
            let entries: [ScheduleEntry]
        }
        struct File: Encodable {
            let format: String
            let exportedAt: Date
            let records: [MemoryRecord]
            let persons: [MemoryPerson]
            /// Build A voice memos (title, summary, to-dos, transcript).
            let memos: [VoiceMemo]
            /// Patch M5: imported documents (metadata and read text; originals only in the optional zip, P2).
            let documents: [ExportedDocument]
            /// Patch M5: schedule sets with their entries.
            let schedules: [ExportedSchedule]
        }
        let docs = importDocs.values.sorted { $0.createdAt < $1.createdAt }
            .map { ExportedDocument(document: $0, text: documentText(docId: $0.id)) }
        let bySet = entriesBySet()
        let sets = importSets.values.sorted { $0.createdAt < $1.createdAt }
            .map { ExportedSchedule(set: $0, entries: bySet[$0.id] ?? []) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let t = now
        let json = try encoder.encode(File(format: "aster-memory-v1", exportedAt: t, records: items, persons: people,
                                                memos: memos, documents: docs, schedules: sets))
        let day = calendar.dateComponents([.year, .month, .day], from: t)
        let fileName = String(format: "aster-memory-%04d-%02d-%02d.json", day.year ?? 0, day.month ?? 0, day.day ?? 0)
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_GB")
        formatter.dateFormat = "d MMM yyyy HH:mm"
        var text = "Aster memory, exported \(formatter.string(from: t))\n\(items.count) notes, \(people.count) people\n\n"
        for record in items {
            text += "- \(record.text)\n  \(record.kind.rawValue)"
            text += record.dateUnknown ? " · saved before the move to this phone" : " · saved \(formatter.string(from: record.createdAt))"
            if let person = record.personId.flatMap({ personsById[$0] }) { text += " · \(person.name)" }
            if record.isPrivate { text += " · private" }
            if record.pinned { text += " · pinned" }
            if let expiry = record.expiresAt { text += " · until \(formatter.string(from: expiry))" }
            text += "\n"
        }
        if !people.isEmpty {
            text += "\nPeople\n"
            for person in people { text += "- \(person.name)\n" }
        }
        if !memos.isEmpty {
            text += "\nVoice memos\n"
            for memo in memos {
                text += "- \(memo.title) · recorded \(formatter.string(from: memo.createdAt))\n"
                if !memo.summary.isEmpty { text += "  \(memo.summary)\n" }
                for todo in memo.todos { text += "  [ ] \(todo)\n" }
                text += "  Transcript: \(memo.transcript)\n"
            }
        }
        if !docs.isEmpty {
            text += "\nDocuments\n"
            for d in docs {
                text += "- \(d.document.title) · \(d.document.kindGuess ?? d.document.kind.rawValue) · saved \(formatter.string(from: d.document.createdAt))\n"
                if let summary = d.document.summary, !summary.isEmpty { text += "  \(summary)\n" }
            }
        }
        if !sets.isEmpty {
            text += "\nTimetables\n"
            for s in sets {
                text += "- \(s.set.label) · \(s.entries.count) entries · \(s.set.status.rawValue)\n"
                for e in s.entries {
                    let day = e.weekday.map { ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"][max(0, min(6, $0 - 1))] } ?? (e.dates?.joined(separator: ", ") ?? "")
                    text += "  \(day) \(e.start)-\(e.end) \(e.title)" + (e.location.map { " · \($0)" } ?? "") + "\n"
                }
            }
        }
        return MemoryExportBundle(json: json, jsonFileName: fileName, text: text,
                                  includesPlaces: items.contains { $0.place != nil })
    }

    // MARK: Backup and sync (§3.3, D1)

    /// D1 (founder 1 Oct): iCloud Keychain preselected. Recovery key returns the 26-character
    /// Base32 key to show once; phone-only needs the explicit copy on the screen.
    func setBackup(_ mode: MemoryBackupMode) async throws -> String? {
        guard state == .ready, let deps else { throw MemoryVaultError.locked }
        guard !readOnly else { throw MemoryVaultRuleError.readOnly }
        let wasOn = backupOn
        var shown: String?
        switch mode {
        case .iCloudKeychain:
            try deps.keys.setSyncedCopy(true)
            if meta.recoveryKey != nil {
                meta.recoveryKey = nil
                try writeMeta()
            }
        case .recoveryKey:
            try deps.keys.setSyncedCopy(false)
            let key = MemoryCrypto.newRecoveryKey()
            meta.recoveryKey = key
            try writeMeta()
            shown = key
        case .phoneOnly:
            try deps.keys.setSyncedCopy(false)
            if meta.recoveryKey != nil {
                meta.recoveryKey = nil
                try writeMeta()
            }
            // Review fix: backup off is NOT Forget everything. It clears the backup items and
            // tombstones only (`confirm:"backup_off"`): the saved-answers shelf stays and no
            // `wipedAt` is written, so other phones never run a wipe.
            if wasOn { pendingBackupOff = true }
        case .undecided:
            break
        }
        let changed = backup.mode != mode || mode == .recoveryKey
        backup.mode = mode
        deps.defaults.set(mode.rawValue, forKey: Keys.backupMode)
        if changed, backupOn { markAllDirty() }
        publish()
        schedulePush()
        if pendingBackupOff, !backupOn, case .done = migration { Task { [weak self] in await self?.sync() } }
        return shown
    }

    /// Push the queue and pull `updatedAt > lastSync` (app start, call start). A `wipedAt` newer
    /// than the last sync runs Forget everything locally. Never on the turn path.
    func sync() async {
        guard state == .ready, !syncing, let transport = deps?.backup, case .done = migration else { return }
        syncing = true
        defer { syncing = false }
        if pendingRemoteWipe {
            do {
                let at = try await transport.wipe()
                lastSeenWipe = at ?? now
                pendingRemoteWipe = false
                pendingDocDeletes = []
                deletedDocs = []
                for (id, var row) in rows where id != MemoryVaultMeta.rowId {
                    row.backupDoc = nil
                    row.dirty = true
                    try? deps?.store.upsert(row)
                    rows[id] = row
                }
                resetImportBackupDocs(markDirty: true)
                setBackupRefused([])
            } catch {
                noteTransportError(error)
                return
            }
        }
        if !readOnly, pendingBackupOff, !backupOn {
            // (Backup on again: `pushQueue` clears first, in its own serialised turn.)
            guard await clearBackupIfPending(transport) else { return }
        }
        guard backupOn else { return }
        if !readOnly {
            let pushed = await pushQueue()
            // Foundation patch F2-8: a delete that did not reach the server would let the pull bring the note back
            // (its document is still there). No pull until the deletes are through.
            if !pushed, !pendingDocDeletes.isEmpty {
                publish()
                return
            }
        }
        await pull()
        publish()
    }

    /// The backup was turned off (phone-only): remove its items and tombstones from the server,
    /// keep the saved answers, write no `wipedAt`. A server without the `backup_off` confirm
    /// gets one delete per known document instead. True when nothing is left to clear.
    private func clearBackupIfPending(_ transport: MemoryBackupTransport) async -> Bool {
        guard pendingBackupOff else { return true }
        let generation = wipeGeneration
        do {
            do {
                try await transport.clearBackup()
            } catch MemoryVaultError.server(let code) where code == "confirm_required" {
                for doc in Set(rows.values.compactMap(\.backupDoc) + pendingDocDeletes) {
                    try await transport.delete(doc: doc)
                }
            }
        } catch MemoryVaultError.server(let code) where Self.routeMissing(code) {
            // No backup routes on this server: nothing was ever stored there.
        } catch {
            noteTransportError(error)
            return false
        }
        guard generation == wipeGeneration else { return false }
        pendingBackupOff = false
        pendingDocDeletes = []
        deletedDocs = []
        for (id, var row) in rows where id != MemoryVaultMeta.rowId && row.backupDoc != nil {
            row.backupDoc = nil
            if backupOn { row.dirty = true }
            try? deps?.store.upsert(row)
            rows[id] = row
        }
        resetImportBackupDocs(markDirty: backupOn)
        setBackupRefused([])
        publish()
        return true
    }

    // MARK: Additive backup calls (M1; M4 renders them)

    /// The recovery key on this phone (Settings → Show recovery key), or nil.
    var currentRecoveryKey: String? { backup.mode == .recoveryKey ? meta.recoveryKey : nil }

    func recoveryKeyShown() { recoveryKeyToShow = nil }

    /// A new phone after the move: restore from the encrypted backup. `recoveryKey` nil = the
    /// iCloud Keychain copy of MK (adopted by `loadOrCreateMasterKey`, or here when this phone
    /// minted its own key before the synced copy arrived). Read-only until `makePrimary()`.
    /// Returns the number of notes restored.
    ///
    /// Review fixes: the key and mode are kept only after a pull that opened the backup (a wrong
    /// recovery key leaves nothing behind); `readOnly` counts notes and people, not the meta row.
    func restoreFromBackup(recoveryKey: String?) async throws -> Int {
        guard state == .ready, let deps, deps.backup != nil else { throw MemoryVaultError.locked }
        var typed: String?
        if let recoveryKey {
            guard MemoryCrypto.recoveryBackupKey(recoveryKey) != nil else { throw MemoryVaultError.decryptFailed }
            typed = recoveryKey.uppercased().filter { $0 != " " && $0 != "-" }
        }
        let previousMode = backup.mode
        let previousKey = meta.recoveryKey
        let previousSync = lastSync
        let before = all.count
        // Review fix: imported documents and timetables count. Adopting the synced key destroys the import store, so
        // a phone holding only imports must not take that path.
        let wasEmpty = all.isEmpty && personsById.isEmpty && importDocs.isEmpty && importSets.isEmpty && importChunks.isEmpty
        // Try the candidate in RAM only.
        backup.mode = typed == nil ? .iCloudKeychain : .recoveryKey
        if let typed { meta.recoveryKey = typed }
        lastSync = nil
        pullSkips = [:]   // F2 review fix: a restore gives every retired item a fresh full pull
        pullHighWater = nil
        var skipped = await pull()
        var opened = all.count > before || !personsById.isEmpty && wasEmpty
        if skipped > 0, !opened, typed == nil, wasEmpty, (try? deps.keys.adoptSyncedCopyIfPresent()) == true {
            // This phone unlocked before the iCloud Keychain copy arrived and minted its own key:
            // drop the empty store sealed under it and open again with the synced key.
            lockDown()
            try? deps.store.destroy()
            try? importStore?.destroy()
            await unlock()
            guard state == .ready else {
                backup.mode = previousMode
                throw MemoryVaultError.decryptFailed
            }
            backup.mode = .iCloudKeychain
            for hook in onKeyChanged { hook() }
            lastSync = nil
            pullSkips = [:]   // F2 review fix: the key changed; items are tried again
            pullHighWater = nil
            skipped = await pull()
            opened = !all.isEmpty || !personsById.isEmpty
        }
        if lastPullFailed != nil || (skipped > 0 && !opened) {
            let unreachable = lastPullFailed
            backup.mode = previousMode
            meta.recoveryKey = previousKey
            lastSync = previousSync
            if let unreachable { throw MemoryVaultError.server(code: unreachable) }
            throw MemoryVaultError.decryptFailed
        }
        if typed != nil { try writeMeta() }
        deps.defaults.set(backup.mode.rawValue, forKey: Keys.backupMode)
        setMigration(.done(at: now))
        restoreAvailable = false
        readOnly = !all.isEmpty || !personsById.isEmpty
        deps.defaults.set(readOnly, forKey: Keys.readOnly)
        publish()
        return max(0, all.count - before)
    }

    /// Additive (integration): AppModel found `memoryMoved` on the server and no vault here.
    func setRestoreAvailable(_ available: Bool) {
        if case .done = migration { restoreAvailable = false; return }
        restoreAvailable = available
    }

    /// This phone becomes the one that writes (§3.3: one primary phone per workspace).
    func makePrimary() {
        readOnly = false
        deps?.defaults.set(false, forKey: Keys.readOnly)
    }

    // MARK: Migration (§12)

    /// S4a dark: a read-only import copy of the server notes (server untouched).
    func importReadOnlyCopy(_ notes: [LegacyNote]) async {
        guard state == .ready else { return }
        if case .done = migration { return }
        let plan = planMigration(notes)
        let wanted = Set(plan.records.map(\.id))
        var map = importMap
        for (noteId, recordId) in map where !wanted.contains(noteId) {
            hardDelete(recordId)
            map[noteId] = nil
        }
        for note in plan.records {
            if let id = map[note.id], let existing = all[id], Data(existing.text.utf8) == Data(note.text.utf8) { continue }
            // New, or edited on the 5-note path since the last import: the old copy is replaced.
            let record = migratedRecord(note)
            if (try? commit(record, push: false)) != nil {
                if let old = map[note.id], old != record.id { hardDelete(old, queueRemote: false) }
                map[note.id] = record.id
            }
        }
        importMap = map
        if case .awaitingChoice = migration {
            migration = .awaitingChoice(count: plan.records.count)
        } else {
            migration = .importedCopy(count: plan.records.count)
        }
        publish()
    }

    func planMigration(_ notes: [LegacyNote]) -> MemoryMigrationPlan {
        var plan = MemoryMigrationPlan()
        for note in notes {
            if note.text.hasPrefix(Self.clipPrefix) { plan.clips.append(note) } else { plan.records.append(note) }
        }
        return plan
    }

    /// Seal, encrypt, write, read back and compare every item; push if backup chosen and wait
    /// for the ack; then `migrate-out` with the verified ids. `notes_changed` -> re-import, retry.
    /// Anything failing before migrate-out deletes nothing.
    func runMigration(_ plan: MemoryMigrationPlan, backup mode: MemoryBackupMode) async throws {
        guard let deps else { throw MemoryVaultError.storeUnavailable }
        if state != .ready { await unlock() }
        guard state == .ready else { throw state == .locked ? MemoryVaultError.locked : MemoryVaultError.storeUnavailable }
        guard !readOnly else { throw MemoryVaultRuleError.readOnly }
        if case .done = migration { return }
        do {
            // 1. Write (reusing the S4a import copy when its text is byte-identical).
            // Review fix (P8 "Forget means gone"): an import copy of a note that is no longer on
            // the server (forgotten on the 5-note path since the import) is deleted, and a copy
            // whose note was edited is replaced, never kept beside the new text.
            var map = importMap
            let wanted = Set(plan.records.map(\.id))
            for (noteId, recordId) in map where !wanted.contains(noteId) {
                hardDelete(recordId, queueRemote: false)
                map[noteId] = nil
            }
            var written: [(LegacyNote, UUID)] = []
            for note in plan.records {
                if let id = map[note.id], let existing = all[id], Data(existing.text.utf8) == Data(note.text.utf8),
                   existing.dateUnknown == (note.savedAt == nil) {
                    written.append((note, id))
                    continue
                }
                let record = migratedRecord(note)
                try commit(record, push: false)
                if let old = map[note.id], old != record.id { hardDelete(old, queueRemote: false) }
                map[note.id] = record.id
                written.append((note, record.id))
            }
            importMap = map
            // 2. Read back from disk, decrypt, compare count and bytes.
            let stored = Dictionary(uniqueKeysWithValues: try deps.store.allRows().map { ($0.id, $0) })
            guard let key = dataKey, written.count == plan.records.count,
                  Set(written.map(\.1)).count == plan.records.count,
                  Set(map.keys) == wanted, Set(map.values) == Set(written.map(\.1)) else {
                throw MemoryVaultError.server(code: "verify_failed")
            }
            for (note, id) in written {
                guard let row = stored[id],
                      let envelope = try? MemoryCrypto.open(row.blob, id: id, version: row.version, binding: deps.workspaceBinding, key: key),
                      let record = envelope.record, Data(record.text.utf8) == Data(note.text.utf8),
                      record.dateUnknown == (note.savedAt == nil) else {
                    throw MemoryVaultError.server(code: "verify_failed")
                }
            }
            // 3. Backup: choose it, then push everything and wait for the server's ack.
            if backup.mode != mode || (mode == .recoveryKey && meta.recoveryKey == nil) {
                if let shown = try await setBackup(mode) { recoveryKeyToShow = shown }
            }
            if backupOn {
                guard deps.backup != nil else { throw MemoryVaultError.server(code: "backup_unavailable") }
                markAllDirty()
                guard await pushQueue() else { throw MemoryVaultError.server(code: "backup_failed") }
            }
            // 4. One server transaction: delete exactly these notes, set memoryMoved.
            guard let transport = deps.backup else { throw MemoryVaultError.server(code: "server_unavailable") }
            // Review fix: remember the move was sent BEFORE sending it, so a lost response (or
            // the app dying) is finished at the next launch, not mistaken for a new phone.
            migrateOutSent = plan.verifiedNoteIds
            try await transport.migrateOut(noteIds: plan.verifiedNoteIds)
            finishMigration()
        } catch {
            let code: String
            switch error {
            case MemoryVaultError.server(let c): code = c
            case MemoryVaultError.locked: code = "memory_locked"
            case MemoryVaultError.tooLarge: code = "too_large"
            case MemoryVaultError.decryptFailed: code = "verify_failed"
            default: code = "failed"
            }
            migration = .failed(code: code)
            throw error
        }
    }

    /// Review fix: `migrate-out` was sent from this phone (ids written before the call) but its
    /// answer never arrived. True while that marker is set and the migrated notes are here.
    var migrateOutWasSent: Bool {
        guard migrateOutSent != nil, state == .ready else { return false }
        if case .done = migration { return false }
        return true
    }

    /// Review fix: the server reports `memoryMoved` and this phone sent the move: retry
    /// `migrate-out` (idempotent once the workspace moved) and finish here. The phone stays the
    /// main phone (never read-only) and nothing is restored over it. When the retry cannot reach
    /// the server, `memoryMoved` (just read from it) already proves the move committed.
    @discardableResult
    func finishInterruptedMigration(serverSaysMoved: Bool) async -> Bool {
        guard let ids = migrateOutSent, migrateOutWasSent, !readOnly else { return false }
        do {
            try await deps?.backup?.migrateOut(noteIds: ids)
        } catch {
            guard serverSaysMoved else { return false }
        }
        finishMigration()
        schedulePush()
        return true
    }

    private func finishMigration() {
        migrateOutSent = nil
        importMap = [:]
        restoreAvailable = false
        setMigration(.done(at: now))
        publish()
    }

    /// Additive (M1): AppModel marks the migration screen as due (`flagMemoryV2`, §7.2).
    func setMigrationAwaitingChoice(count: Int) {
        switch migration {
        case .done: return
        default: migration = .awaitingChoice(count: count)
        }
    }

    /// Additive (M1): the device token expired: "Pair again to bring your notes" (§12 step 7).
    func setMigrationNeedsPairing() {
        if case .done = migration { return }
        migration = .needsPairing
    }

    // MARK: - Internals

    private enum Keys {
        static let migratedAt = "aster.memory.v2.migratedAt"
        static let backupMode = "aster.memory.v2.backupMode"
        static let lastSync = "aster.memory.v2.lastSync"
        static let lastSeenWipe = "aster.memory.v2.lastSeenWipe"
        static let epoch = "aster.memory.v2.epoch"
        static let pendingForgets = "aster.memory.v2.pendingForgets"
        static let pendingDocDeletes = "aster.memory.v2.pendingDocDeletes"
        static let pendingRemoteWipe = "aster.memory.v2.pendingRemoteWipe"
        static let pendingBackupOff = "aster.memory.v2.pendingBackupOff"
        static let migrateOutSent = "aster.memory.v2.migrateOutSent"
        static let dismissedFixups = "aster.memory.v2.dismissedPersonFixups"
        static let importMap = "aster.memory.v2.importMap"
        static let uses = "aster.memory.v2.uses"
        static let readOnly = "aster.memory.v2.readOnly"
        static let pendingForgetAll = "aster.memory.v2.pendingForgetAll"
        /// Patch M5: ids of rows the server refused with `memory_full` (ids only).
        static let backupRefused = "aster.memory.v2.backupRefused"
        /// F2 review fix: backup document id -> how many pulls could not open it (opaque ids and counts only).
        static let pullSkips = "aster.memory.v2.pullSkips"
        /// F2 review fix: the newest `updatedAt` / `deletedAt` any pull applied (the cursor can sit below it).
        static let pullHighWater = "aster.memory.v2.pullHighWater"
    }

    static let clipPrefix = "AI answer saved by you."

    private var now: Date { deps?.now() ?? Date() }
    private var calendar: Calendar { deps?.calendar ?? .current }
    private var defaults: UserDefaults { deps?.defaults ?? .standard }
    private var backupOn: Bool { backup.mode == .iCloudKeychain || backup.mode == .recoveryKey }

    private static func isVoice(_ source: MemorySource) -> Bool {
        switch source {
        case .voiceAsked, .voiceAgreed, .saveThat, .lensSave: return true
        case .phoneTyped, .phoneEdited, .migrated: return false
        case .autoLearned: return true
        }
    }

    private static func routeMissing(_ code: String) -> Bool { code == "not_found" }

    private static func newPerson(name: String, at date: Date) -> MemoryPerson {
        var aliases = [name.lowercased()]
        if let first = name.split(separator: " ").first.map({ String($0).lowercased() }), first != aliases[0] {
            aliases.append(first)
        }
        return MemoryPerson(id: UUID(), name: name, aliases: aliases, relation: nil, createdAt: date, updatedAt: date)
    }

    private func writeRefusal() -> MemoryToolError? {
        switch state {
        case .off: return .memoryOff
        case .locked: return .memoryLocked
        case .failed: return .failed
        case .ready: return readOnly || forgetEverythingPending ? .failed : nil
        }
    }

    private func migratedRecord(_ note: LegacyNote) -> MemoryRecord {
        let spans = MemorySealer.seal(note.text, askedPrivate: false)
        let t = note.savedAt ?? now
        return MemoryRecord(
            id: UUID(), kind: .fact, text: note.text,
            subject: MemoryConflicts.subject(for: note.text, kind: .fact, personId: nil), sealedSpans: spans,
            isPrivate: MemorySealer.isPrivate(note.text, spans: spans, privateHint: false, personLinked: false),
            pinned: false, personId: nil, place: nil, createdAt: t, updatedAt: t, dateUnknown: note.savedAt == nil,
            timeZone: calendar.timeZone.identifier, expiresAt: nil, source: .migrated, consentSurface: .phone, version: 1)
    }

    /// Encrypts and writes one envelope; the row is queued for the backup unless it is `meta`.
    private func write(_ envelope: MemoryEnvelope, id: UUID, version: Int, updatedAt: Date) throws {
        guard let deps, let key = dataKey else { throw MemoryVaultError.locked }
        let blob = try MemoryCrypto.seal(envelope, id: id, version: version, binding: deps.workspaceBinding, key: key)
        var row = rows[id] ?? MemoryBlobRow(id: id, version: version, updatedAt: updatedAt, blob: blob, backupDoc: nil, dirty: false)
        row.version = version
        row.updatedAt = updatedAt
        row.blob = blob
        row.dirty = id != MemoryVaultMeta.rowId
        try deps.store.upsert(row)
        rows[id] = row
    }

    private func writeMeta() throws {
        try write(MemoryEnvelope(meta: meta), id: MemoryVaultMeta.rowId, version: (rows[MemoryVaultMeta.rowId]?.version ?? 0) + 1,
                  updatedAt: now)
    }

    /// Local commit ("Saved" is allowed only after this returns), then the queued push.
    private func commit(_ record: MemoryRecord, push: Bool = true) throws {
        if let pid = record.personId, let person = pendingPersons.removeValue(forKey: pid) {
            try write(MemoryEnvelope(person: person), id: person.id, version: 1, updatedAt: person.updatedAt)
            personsById[person.id] = person
            personCreatedBy[record.id] = person.id
        }
        try write(MemoryEnvelope(record: record), id: record.id, version: record.version, updatedAt: record.updatedAt)
        all[record.id] = record
        publish()
        if push { schedulePush() }
    }

    private func mutate(_ id: UUID, _ change: (inout MemoryRecord) -> Void) throws -> MemoryRecord {
        guard state == .ready else { throw MemoryVaultError.locked }
        guard !readOnly else { throw MemoryVaultRuleError.readOnly }
        guard !forgetEverythingPending, var record = all[id], !hidden.contains(id) else { throw MemoryVaultRuleError.notFound }
        change(&record)
        record.version += 1
        record.updatedAt = max(now, record.updatedAt)
        try write(MemoryEnvelope(record: record), id: id, version: record.version, updatedAt: record.updatedAt)
        all[id] = record
        publish()
        schedulePush()
        return record
    }

    /// Deletes a row locally and queues its backup document for a tombstone.
    private func hardDelete(_ id: UUID, queueRemote: Bool = true) {
        if importRows[id] != nil {
            hardDeleteImport(id, queueRemote: queueRemote)
            return
        }
        try? deps?.store.delete(id: id)
        if queueRemote, let doc = rows[id]?.backupDoc { pendingDocDeletes.append(doc) }
        rows[id] = nil
        all[id] = nil
        personsById[id] = nil
        memoHeads[id] = nil
        memoParts[id] = nil
        hidden.remove(id)
        usesLog[id] = nil
        shortIds.remove(id)
        persistedPendingForgets.remove(id)
        if opaqueMain.removeValue(forKey: id) != nil { opaqueRowCount = opaqueMain.count + opaqueImport.count }
        if backupRefused.contains(id) { var set = backupRefused; set.remove(id); setBackupRefused(set) }
    }

    private func sweepExpired() {
        let t = now
        for record in all.values where !hidden.contains(record.id) {
            if let expiry = record.expiresAt, expiry.addingTimeInterval(MemoryLimits.expiredGraceSeconds) <= t {
                hardDelete(record.id)
            }
        }
    }

    private func markAllDirty() {
        for (id, var row) in rows where id != MemoryVaultMeta.rowId && !row.dirty {
            row.dirty = true
            try? deps?.store.upsert(row)
            rows[id] = row
        }
        for (id, var row) in importRows where !row.dirty && isBackedUpImport(id) {
            row.dirty = true
            try? importStore?.upsert(row)
            importRows[id] = row
        }
    }

    private func publish() {
        let t = now
        let visible = forgetEverythingPending ? [] : all.values.filter { !hidden.contains($0.id) }
        records = visible.filter { !$0.isExpired(at: t) }.sorted { $0.createdAt > $1.createdAt }
        expired = visible.filter { $0.isExpired(at: t) }.sorted { ($0.expiresAt ?? t) > ($1.expiresAt ?? t) }
        persons = forgetEverythingPending ? []
            : personsById.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let refused = backupRefused
        backup.pendingPushes = rows.values.filter { $0.dirty && $0.id != MemoryVaultMeta.rowId && !refused.contains($0.id) }.count
            + importRows.values.filter { $0.dirty && !refused.contains($0.id) }.count + pendingDocDeletes.count
        backup.lastSync = lastSync
        publishImport()
        let fixups = forgetEverythingPending ? [] : computePersonFixups()
        if fixups != personFixups { personFixups = fixups }
        let joined = forgetEverythingPending ? [] : joinedMemos()
        if joined != memos { memos = joined }
        embeddings.refresh(records: records)
    }

    /// Memo heads with their transcript slices joined in order, newest first. A slice that has not
    /// arrived yet (a pull in progress) leaves the transcript short; it fills in on the next pull.
    private func joinedMemos() -> [VoiceMemo] {
        var bySlices: [String: [MemoTranscriptPart]] = [:]
        for part in memoParts.values { bySlices[part.memoId, default: []].append(part) }
        return memoHeads.values.map { head in
            var memo = head.memo
            let parts = (bySlices[memo.id] ?? []).filter { head.partIds.contains($0.id) }.sorted { $0.index < $1.index }
            memo.transcript = parts.map(\.text).joined()
            return memo
        }.sorted { $0.createdAt > $1.createdAt }
    }

    private func setMigration(_ value: MemoryMigrationState) {
        migration = value
        if case .done(let at) = value { defaults.set(at.timeIntervalSince1970, forKey: Keys.migratedAt) }
    }

    // MARK: Push and pull

    private func schedulePush() {
        guard backupOn, !readOnly, case .done = migration, deps?.backup != nil else { return }
        Task { [weak self] in _ = await self?.pushQueue() }
    }

    /// The bytes the server stores for a row: `id || sealed`, sealed under DK (iCloud Keychain
    /// mode) or under the recovery-derived key.
    private func backupBlob(for row: MemoryBlobRow) -> Data? {
        guard let deps else { return nil }
        if importRows[row.id] != nil {
            // Patch M5: import rows travel under the import key (iCloud Keychain mode) or the recovery import key.
            guard backup.mode == .recoveryKey else { return MemoryBackupFraming.frame(id: row.id, sealed: row.blob) }
            guard let importKey, let rk = meta.recoveryKey, let backupKey = MemoryCrypto.recoveryImportBackupKey(rk),
                  let plain = try? MemoryCrypto.openRaw(row.blob, id: row.id, version: row.version, binding: deps.workspaceBinding, key: importKey),
                  let sealed = try? MemoryCrypto.sealRaw(plain, id: row.id, version: row.version, binding: deps.workspaceBinding, key: backupKey)
            else { return nil }
            return MemoryBackupFraming.frame(id: row.id, sealed: sealed)
        }
        if backup.mode == .recoveryKey {
            guard let dataKey, let rk = meta.recoveryKey, let backupKey = MemoryCrypto.recoveryBackupKey(rk),
                  let envelope = try? MemoryCrypto.open(row.blob, id: row.id, version: row.version, binding: deps.workspaceBinding, key: dataKey),
                  let sealed = try? MemoryCrypto.seal(envelope, id: row.id, version: row.version, binding: deps.workspaceBinding, key: backupKey)
            else { return nil }
            return MemoryBackupFraming.frame(id: row.id, sealed: sealed)
        }
        return MemoryBackupFraming.frame(id: row.id, sealed: row.blob)
    }

    private var pullKey: SymmetricKey? {
        if backup.mode == .recoveryKey { return meta.recoveryKey.flatMap(MemoryCrypto.recoveryBackupKey) }
        return dataKey
    }

    /// Patch M5: the key import rows are pulled with (tried after `pullKey`).
    private var importPullKey: SymmetricKey? {
        if backup.mode == .recoveryKey { return meta.recoveryKey.flatMap(MemoryCrypto.recoveryImportBackupKey) }
        return importKey
    }

    /// Pushes tombstones then dirty rows, oldest first. True when the queue is empty. One push
    /// runs at a time (a second caller waits), so a row never gets two backup documents.
    @discardableResult
    private func pushQueue() async -> Bool {
        while let running = pushInFlight {
            _ = await running.value
            // Whoever resumes first clears the finished push (no spinning on a done task).
            if pushInFlight == running { pushInFlight = nil }
        }
        let task = Task { await self.pushQueueOnce() }
        pushInFlight = task
        let ok = await task.value
        if pushInFlight == task { pushInFlight = nil }
        return ok
    }

    private func pushQueueOnce() async -> Bool {
        guard state == .ready, let transport = deps?.backup, backupOn else { return false }
        // Turned off and on again before the clear reached the server: clear first, then push
        // every row under new documents (setBackup marked them dirty).
        guard await clearBackupIfPending(transport) else { return false }
        let generation = wipeGeneration
        while let doc = pendingDocDeletes.first {
            do {
                try await transport.delete(doc: doc)
                guard generation == wipeGeneration else { return false }
                pendingDocDeletes.removeAll { $0 == doc }
                // F2-8: a page already on the wire may still carry this document: never re-apply it.
                deletedDocs.insert(doc)
                // Patch M5: something was deleted on the server, so refused rows may fit now (one try each).
                if !backupRefused.isEmpty { setBackupRefused([]) }
            } catch {
                noteTransportError(error)
                publish()
                return false
            }
        }
        let refused = backupRefused
        let queue = (rows.values.filter { $0.dirty && $0.id != MemoryVaultMeta.rowId }
                     + importRows.values.filter { $0.dirty && isBackedUpImport($0.id) })
            .filter { !refused.contains($0.id) }
            .sorted { $0.updatedAt < $1.updatedAt }
        for row in queue {
            guard let blob = backupBlob(for: row) else { continue }
            let isImport = importRows[row.id] != nil
            let doc = row.backupDoc ?? Self.newDocId()
            do {
                let result = try await transport.put(doc: doc, blob: blob, version: row.version, ifVersion: nil)
                // Forget everything ran meanwhile: the server wipe (after this put) removes it.
                guard generation == wipeGeneration, state == .ready else { return false }
                guard var current = isImport ? importRows[row.id] : rows[row.id] else {
                    // Deleted while the push was in flight: tombstone it.
                    pendingDocDeletes.append(result.doc)
                    continue
                }
                current.backupDoc = result.doc
                if current.version == row.version, current.blob == row.blob { current.dirty = false }
                if isImport {
                    try? importStore?.upsert(current)
                    importRows[row.id] = current
                } else {
                    try? deps?.store.upsert(current)
                    rows[row.id] = current
                }
                backup.serverMissing = false
            } catch MemoryVaultError.server(let code) where code == "memory_full" {
                // Patch M5 (SPEC §2.5): the server is at its document cap. This row stays on the phone, marked, and is
                // not retried until something is deleted; the rest of the queue still goes (updates may fit).
                guard generation == wipeGeneration else { return false }
                var set = backupRefused
                set.insert(row.id)
                setBackupRefused(set)
            } catch {
                noteTransportError(error)
                publish()
                return false
            }
        }
        publish()
        let stillRefused = backupRefused
        return rows.values.allSatisfy { !$0.dirty || $0.id == MemoryVaultMeta.rowId || stillRefused.contains($0.id) }
            && importRows.values.allSatisfy { !$0.dirty || stillRefused.contains($0.id) }
            && pendingDocDeletes.isEmpty
    }

    /// Pulls `updatedAt > lastSync`. Returns how many blobs could not be opened.
    @discardableResult
    private func pull() async -> Int {
        guard state == .ready, let deps, let transport = deps.backup, let key = pullKey else { return 0 }
        let generation = wipeGeneration
        lastPullFailed = nil
        var cursor: String?
        let since = lastSync
        var newest = lastSync
        var skipped = 0
        // Foundation patch F2-3: the cursor never moves past a skipped item. `skipFloor` is the earliest skipped item's
        // `updatedAt`; a skipped item without one freezes the cursor where this pull found it.
        var skipFloor: Date?
        var skipWithoutTime = false
        // F2 review fix: an item that could not be opened in `maxPullSkips` pulls is retired: it no longer holds the
        // cursor (it stays listed in `pullSkips` until a restore or a key change starts a full pull again).
        var skipCounts = pullSkips
        // F2 review fix: what this phone already applied, even when a held cursor fetches it again.
        let seenUpTo = [since, pullHighWater].compactMap { $0 }.max()
        func noteSkip(_ item: MemoryBackupDoc) {
            skipped += 1
            let count = (skipCounts[item.doc] ?? 0) + 1
            skipCounts[item.doc] = count
            guard !Self.pullSkipRetired(count: count) else { return }
            if let at = item.updatedAt { skipFloor = min(skipFloor ?? at, at) } else { skipWithoutTime = true }
        }
        repeat {
            let page: MemoryBackupPage
            do {
                page = try await transport.page(since: lastSync, cursor: cursor)
            } catch {
                noteTransportError(error)
                if case MemoryVaultError.server(let code) = error { lastPullFailed = code } else { lastPullFailed = "transport" }
                return skipped
            }
            // A wipe ran while this page was on the wire: the old key's items must not land in
            // the fresh vault (review fix).
            guard generation == wipeGeneration, state == .ready else { return skipped }
            if let wiped = page.wipedAt, wiped > max(lastSeenWipe ?? .distantPast, epoch ?? .distantPast) {
                // The owner wiped the backup on the web (§7.5, F11): this phone forgets everything.
                lastSeenWipe = wiped
                _ = wipeLocal()
                await unlock()
                if backup.mode == .iCloudKeychain { try? deps.keys.setSyncedCopy(true) }
                return skipped
            }
            for item in page.items {
                if let deleted = item.deletedAt {
                    newest = max(newest ?? deleted, deleted)
                    applyTombstone(doc: item.doc, deletedAt: deleted, pullSince: seenUpTo)
                    skipCounts[item.doc] = nil
                    continue
                }
                guard let b64 = item.blob, let data = Data(base64Encoded: b64), let framed = MemoryBackupFraming.unframe(data),
                      let version = item.version else {
                    noteSkip(item)
                    continue
                }
                // Patch M5 (SPEC §2.1 rule 2): main key first, then the import key; both fail -> skipped as before.
                if let opened = try? MemoryCrypto.openTolerant(framed.sealed, id: framed.id, version: version,
                                                               binding: deps.workspaceBinding, key: key) {
                    switch opened {
                    case .envelope(let envelope): applyRemote(envelope, id: framed.id, version: version, doc: item.doc)
                    case .opaque: _ = keepRemoteOpaque(framed.sealed, id: framed.id, version: version, doc: item.doc,
                                                       updatedAt: item.updatedAt, pulledWith: key, intoImport: false)
                    }
                } else if let importPullKey, importStore != nil,
                          let opened = try? MemoryCrypto.openImport(framed.sealed, id: framed.id, version: version,
                                                                    binding: deps.workspaceBinding, key: importPullKey) {
                    let kept: Bool
                    switch opened {
                    case .envelope(let envelope): kept = applyRemoteImport(envelope, id: framed.id, version: version, doc: item.doc)
                    case .opaque: kept = keepRemoteOpaque(framed.sealed, id: framed.id, version: version, doc: item.doc,
                                                          updatedAt: item.updatedAt, pulledWith: importPullKey, intoImport: true)
                    }
                    // Not written (store failed): fetched again next time, never passed over.
                    guard kept else {
                        noteSkip(item)
                        continue
                    }
                } else {
                    noteSkip(item)
                    continue
                }
                // Only items that were applied advance the cursor (review fix): a skipped item is
                // fetched again rather than silently passed over.
                if let updated = item.updatedAt { newest = max(newest ?? updated, updated) }
                skipCounts[item.doc] = nil
            }
            cursor = page.next
        } while cursor != nil
        if skipCounts != pullSkips { pullSkips = skipCounts }
        if let newest, newest > (pullHighWater ?? .distantPast) { pullHighWater = newest }
        lastSync = Self.pullCursor(previous: since, newest: newest, skipFloor: skipFloor, skipWithoutTime: skipWithoutTime)
        backup.serverMissing = false
        return skipped
    }

    /// Foundation patch F2-3 (PURE): where the next pull starts (`updatedAt > cursor`). Before, a later item in the
    /// same pull moved `lastSync` past a skipped item, so the skipped item was never fetched again. Now the cursor
    /// stops just before the earliest skipped item (`skipEpsilon`), never before where the pull started; a skipped
    /// item with no time freezes it at the start.
    static let skipEpsilon: TimeInterval = 0.001

    /// F2 review fix: pulls an unopenable item may hold the cursor before it is retired (one bad item no longer makes
    /// every sync re-download and re-apply the tail after it).
    static let maxPullSkips = 3

    static func pullSkipRetired(count: Int) -> Bool { count >= maxPullSkips }

    /// F2 review fix (PURE): a pulled tombstone frees room on the server for `memory_full`-refused rows only when it is
    /// new to this phone: deleted after everything earlier pulls applied (`pullSince` = max(the pull's start, the
    /// newest item ever applied); nil = nothing applied yet) and not this phone's own delete (whose push already
    /// cleared the refusals). A re-applied old tombstone (a held cursor fetching the tail again) frees nothing.
    static func tombstoneFreesRoom(deletedAt: Date, pullSince: Date?, deletedHere: Bool) -> Bool {
        guard !deletedHere else { return false }
        guard let pullSince else { return true }
        return deletedAt > pullSince
    }

    /// F2 review fix: documents that could not be opened, with how many pulls tried (Diagnostics; ids only).
    var unopenableBackupDocs: [String: Int] { pullSkips }

    static func pullCursor(previous: Date?, newest: Date?, skipFloor: Date?, skipWithoutTime: Bool) -> Date? {
        if skipWithoutTime { return previous }
        guard let floor = skipFloor else { return newest }
        let justBefore = floor.addingTimeInterval(-skipEpsilon)
        var cursor = newest.map { min($0, justBefore) } ?? justBefore
        // Never behind where this pull started; `previous` < the skipped item (a page only holds items after it), so
        // the skipped item is fetched again either way.
        if let previous { cursor = max(cursor, previous) }
        return cursor
    }

    /// F2-8: this phone deleted the document (the server delete is queued, or went through after the page now being
    /// applied was read): a pulled copy must never bring the note back.
    func docDeletedLocally(_ doc: String) -> Bool { pendingDocDeletes.contains(doc) || deletedDocs.contains(doc) }

    private func applyRemote(_ envelope: MemoryEnvelope, id: UUID, version: Int, doc: String) {
        guard envelope.meta == nil, !hidden.contains(id), !docDeletedLocally(doc) else { return }
        let remoteUpdated = envelope.updatedAt ?? .distantPast
        if let local = rows[id] {
            let remoteWins = version > local.version || (version == local.version && remoteUpdated > local.updatedAt)
            guard remoteWins else {
                if local.backupDoc == nil, var row = rows[id] {
                    row.backupDoc = doc
                    try? deps?.store.upsert(row)
                    rows[id] = row
                }
                return
            }
        }
        do {
            try write(envelope, id: id, version: version, updatedAt: remoteUpdated)
        } catch {
            return
        }
        if var row = rows[id] {
            row.backupDoc = doc
            row.dirty = false
            try? deps?.store.upsert(row)
            rows[id] = row
        }
        if let record = envelope.record { all[id] = record }
        if let person = envelope.person { personsById[id] = person }
        if let head = envelope.memo { memoHeads[id] = head }
        if let part = envelope.memoPart { memoParts[id] = part }
    }

    /// A tombstone beats an older local edit; a newer local edit is re-pushed under a new doc.
    private func applyTombstone(doc: String, deletedAt: Date, pullSince: Date?) {
        let deletedHere = deletedDocs.contains(doc)
        deletedDocs.remove(doc)   // F2-8: the server's own tombstone arrived
        // Patch M5: a deletion on the server frees room for refused rows (tried once more at the next push). F2 review
        // fix: only a tombstone new to this phone (an old one re-applied by a held cursor frees nothing).
        if !backupRefused.isEmpty,
           Self.tombstoneFreesRoom(deletedAt: deletedAt, pullSince: pullSince, deletedHere: deletedHere) {
            setBackupRefused([])
        }
        if applyImportTombstone(doc: doc, deletedAt: deletedAt) { return }
        guard let (id, row) = rows.first(where: { $0.value.backupDoc == doc }) else { return }
        if row.updatedAt <= deletedAt {
            hardDelete(id, queueRemote: false)
        } else {
            var updated = row
            updated.backupDoc = nil
            updated.dirty = true
            try? deps?.store.upsert(updated)
            rows[id] = updated
        }
    }

    private func noteTransportError(_ error: Error) {
        if case MemoryVaultError.server(let code) = error, Self.routeMissing(code) { backup.serverMissing = true }
    }

    /// 22 base64url characters from 16 random bytes: `^[A-Za-z0-9_-]{16,64}$`, never the item id.
    private static func newDocId() -> String {
        let bytes = (0..<16).map { _ in UInt8.random(in: 0...255) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Local half of Forget everything (§7.3 steps 1, 2, 4). Returns the first local error.
    private func wipeLocal() -> Error? {
        wipeGeneration += 1
        var firstError: Error?
        do { try deps?.store.destroy() } catch { firstError = error }
        // Patch M5: the import store goes with it (documents, thumbs, text parts, sets, chunks).
        do { try importStore?.destroy() } catch { firstError = firstError ?? error }
        do { try deps?.keys.destroy() } catch { firstError = firstError ?? error }
        let mode = backup.mode
        lockDown()
        usesLog = [:]
        personCreatedBy = [:]
        pendingDocDeletes = []
        deletedDocs = []
        if let defaults = deps?.defaults {
            for key in [Keys.importMap, Keys.uses, Keys.pendingForgets, Keys.pendingDocDeletes, Keys.lastSync, Keys.epoch, Keys.readOnly,
                        Keys.migrateOutSent, Keys.pendingBackupOff, Keys.dismissedFixups, Keys.backupRefused, Keys.pullSkips,
                        Keys.pullHighWater] {
                defaults.removeObject(forKey: key)
            }
        }
        readOnly = false
        // The recovery key lived inside the destroyed store: that mode must be chosen again.
        if mode == .recoveryKey {
            backup.mode = .undecided
            deps?.defaults.set(MemoryBackupMode.undecided.rawValue, forKey: Keys.backupMode)
        }
        backup.lastSync = nil
        backup.pendingPushes = 0
        backupRefusedCount = 0
        for hook in onWipe { hook() }
        return firstError
    }

    /// The local half of an interrupted Forget everything (found at unlock): local wipe now, the
    /// backup wipe queued for the next sync.
    private func completeForgetEverythingLocally() {
        pendingForgetAll = false
        forgetEverythingPending = false
        _ = wipeLocal()
        if case .done = migration, deps?.backup != nil { pendingRemoteWipe = true }
    }

    // MARK: Persisted ids, dates and modes (no text)

    private func loadPersisted() {
        let d = defaults
        if d.object(forKey: Keys.migratedAt) != nil {
            migration = .done(at: Date(timeIntervalSince1970: d.double(forKey: Keys.migratedAt)))
        }
        backup.mode = d.string(forKey: Keys.backupMode).flatMap(MemoryBackupMode.init(rawValue:)) ?? .undecided
        backup.lastSync = lastSync
        readOnly = d.bool(forKey: Keys.readOnly)
        backupRefusedCount = backupRefused.count
        if let data = d.data(forKey: Keys.uses), let list = try? JSONDecoder().decode([MemoryUse].self, from: data) {
            usesLog = Dictionary(grouping: list, by: \.recordId)
        }
    }

    private func persistUses() {
        let list = usesLog.values.flatMap { $0 }
        defaults.set(try? JSONEncoder().encode(list), forKey: Keys.uses)
    }

    private func date(_ key: String) -> Date? {
        defaults.object(forKey: key) == nil ? nil : Date(timeIntervalSince1970: defaults.double(forKey: key))
    }

    private func setDate(_ value: Date?, _ key: String) {
        if let value { defaults.set(value.timeIntervalSince1970, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    private var lastSync: Date? {
        get { date(Keys.lastSync) }
        set { setDate(newValue, Keys.lastSync); backup.lastSync = newValue }
    }

    private var lastSeenWipe: Date? {
        get { date(Keys.lastSeenWipe) }
        set { setDate(newValue, Keys.lastSeenWipe) }
    }

    private var epoch: Date? {
        get { date(Keys.epoch) }
        set { setDate(newValue, Keys.epoch) }
    }

    private var pendingRemoteWipe: Bool {
        get { defaults.bool(forKey: Keys.pendingRemoteWipe) }
        set { defaults.set(newValue, forKey: Keys.pendingRemoteWipe) }
    }

    private var pendingBackupOff: Bool {
        get { defaults.bool(forKey: Keys.pendingBackupOff) }
        set { defaults.set(newValue, forKey: Keys.pendingBackupOff) }
    }

    /// Review fix: the note ids sent with `migrate-out`, written BEFORE the call. If the response is
    /// lost (or the app dies), the next launch sees `memoryMoved` and finishes the move here
    /// instead of treating this phone as a new one. Ids only.
    private var migrateOutSent: [String]? {
        get { defaults.stringArray(forKey: Keys.migrateOutSent) }
        set { if let newValue { defaults.set(newValue, forKey: Keys.migrateOutSent) } else { defaults.removeObject(forKey: Keys.migrateOutSent) } }
    }

    private var pendingForgetAll: Bool {
        get { defaults.bool(forKey: Keys.pendingForgetAll) }
        set { defaults.set(newValue, forKey: Keys.pendingForgetAll) }
    }

    /// F2-8: documents whose server delete went through in this run (cleared by their tombstone or a wipe). RAM only:
    /// after a restart the tombstone is already on the server, so a pull returns the tombstone, not the note.
    private var deletedDocs: Set<String> = []

    private var pendingDocDeletes: [String] {
        get { defaults.stringArray(forKey: Keys.pendingDocDeletes) ?? [] }
        set { defaults.set(newValue, forKey: Keys.pendingDocDeletes) }
    }

    private var persistedPendingForgets: Set<UUID> {
        get { Set((defaults.stringArray(forKey: Keys.pendingForgets) ?? []).compactMap(UUID.init(uuidString:))) }
        set { defaults.set(newValue.map(\.uuidString), forKey: Keys.pendingForgets) }
    }

    private var dismissedFixups: Set<UUID> {
        get { Set((defaults.stringArray(forKey: Keys.dismissedFixups) ?? []).compactMap(UUID.init(uuidString:))) }
        set { defaults.set(newValue.map(\.uuidString), forKey: Keys.dismissedFixups) }
    }

    /// Patch M5: ids of rows refused with `409 memory_full` (persisted ids only, never text).
    private var pullHighWater: Date? {
        get { date(Keys.pullHighWater) }
        set { setDate(newValue, Keys.pullHighWater) }
    }

    /// F2 review fix: see `Keys.pullSkips`.
    private var pullSkips: [String: Int] {
        get { (defaults.dictionary(forKey: Keys.pullSkips) as? [String: Int]) ?? [:] }
        set { if newValue.isEmpty { defaults.removeObject(forKey: Keys.pullSkips) } else { defaults.set(newValue, forKey: Keys.pullSkips) } }
    }

    private var backupRefused: Set<UUID> {
        get { Set((defaults.stringArray(forKey: Keys.backupRefused) ?? []).compactMap(UUID.init(uuidString:))) }
        set { defaults.set(newValue.map(\.uuidString), forKey: Keys.backupRefused) }
    }

    private func setBackupRefused(_ ids: Set<UUID>) {
        backupRefused = ids
        if backupRefusedCount != ids.count { backupRefusedCount = ids.count }
    }

    /// Legacy note id -> record id of the S4a import copy (ids only).
    private var importMap: [String: UUID] {
        get { (defaults.dictionary(forKey: Keys.importMap) as? [String: String] ?? [:]).compactMapValues(UUID.init(uuidString:)) }
        set { defaults.set(newValue.mapValues(\.uuidString), forKey: Keys.importMap) }
    }
}

/// One §9 "Which person?" row (review fix: cached by the vault).
struct MemoryPersonFixupItem: Equatable {
    let record: MemoryRecord
    let candidates: [MemoryPerson]
}

// MARK: - Patch M5 import store (docs/memory-import-m5/SPEC.md rev 2 §2.1-§2.5; owner P5)

/// What one read of the import store produced (nil from `loadImportRows` = an authentication failure).
struct MemoryImportLoad {
    var rows: [UUID: MemoryBlobRow] = [:]
    var documents: [UUID: MemoryDocument] = [:]
    var thumbs: [UUID: DocThumb] = [:]
    var textParts: [UUID: MemoryDocTextPart] = [:]
    var sets: [UUID: ScheduleSet] = [:]
    var chunks: [UUID: ScheduleEntryChunk] = [:]
    var opaque: [UUID: MemoryBlobRow] = [:]
}

/// The schedule read side for P2/P3 off the main actor: a lock-protected copy the vault refreshes on every change
/// (`MemoryVault.scheduleReader`). The vault's own `scheduleSnapshot` is the same value on the main actor.
final class ScheduleSnapshotBox: ScheduleStoreReading, @unchecked Sendable {
    private let lock = NSLock()
    private var value = ScheduleSnapshot()

    var scheduleSnapshot: ScheduleSnapshot { lock.withLock { value } }

    func set(_ snapshot: ScheduleSnapshot) { lock.withLock { value = snapshot } }
}

extension MemoryVault {
    /// Replaced sets stay this long under "Replaced" with Restore (SPEC §4.6 rule 3).
    nonisolated static let replacedKeepSeconds: Double = 30 * 24 * 3600
    /// Per-entry list caps that keep one entry far below a row (T9).
    nonisolated static let entryDatesMax = 120
    nonisolated static let entryRangesMax = 40
    nonisolated static let entryWeeksMax = 20
    nonisolated static let weeksTextChars = 80
    nonisolated static let groupChars = 80

    // MARK: Read

    /// True when imports can be written: ready, writable phone, import store attached and keyed.
    var importReady: Bool {
        state == .ready && !readOnly && !forgetEverythingPending && importStore != nil && importKey != nil
    }

    /// Documents in the import store (the 1,000 cap counts these).
    var documentCount: Int { importDocs.count }

    func document(id: UUID) -> MemoryDocument? { importDocs[id] }

    /// Bumped by every Forget everything (local or a web wipe): the importer drops a read that started before it.
    var importGeneration: Int { wipeGeneration }

    /// Live documents with these original bytes (accept rule, SPEC §3.5 step 1).
    func documents(sha256: String) -> [MemoryDocument] {
        importDocs.values.filter { $0.sha256 == sha256 }.sorted { $0.createdAt > $1.createdAt }
    }

    func thumb(id: UUID) -> DocThumb? { importThumbs[id] }

    /// The document's read text (sealed spans already replaced by `[sealed]`), parts joined in order.
    func documentText(docId: UUID) -> String {
        importTextParts.values.filter { $0.docId == docId }.sorted { $0.index < $1.index }.map(\.text).joined()
    }

    /// Facts that came from a document (`MemoryRecord.documentId`), hidden ones excluded.
    func importedFacts(documentId: UUID) -> [MemoryRecord] {
        records.filter { $0.linkedDocumentIds.contains(documentId) }
    }

    /// A lock-protected copy of `scheduleSnapshot` for readers outside the main actor (P3's pure resolver callers).
    var scheduleReader: ScheduleSnapshotBox { scheduleBox }

    // MARK: Attach

    /// Adds the import store after `configure` (the integrator's call site; AppModel+Import). Before unlock it is
    /// simply kept; on a ready vault its rows are read at once. An authentication failure in the import store
    /// leaves imports off (the main vault stays ready) and is counted as one opaque row.
    func attachImportStore(_ store: MemoryBlobStore) {
        guard importStore !== store else { return }
        importStore = store
        guard state == .ready, let deps, let key = importKey else { return }
        guard let load = loadImportRows(key: key, binding: deps.workspaceBinding) else {
            importStore = nil
            return
        }
        applyLoadedImport(load)
        importChanged()
    }

    // MARK: Write (the importer, P5; the Memory page edits, P2)

    /// Commits a NEW document row (and its thumb row when given). This is the "Saved" moment (SPEC §3.5 step 2):
    /// callers say "Saved" only after this returns.
    @discardableResult
    func commitDocument(_ document: MemoryDocument, thumbJPEG: Data? = nil) throws -> MemoryDocument {
        try importWriteCheck()
        guard importDocs[document.id] == nil else { throw MemoryVaultRuleError.invalidText }
        guard importDocs.count < MemoryLimits.documents else { throw MemoryVaultRuleError.documentsFull }
        var doc = Self.clamped(document)
        doc.version = 1
        if let jpeg = thumbJPEG, jpeg.count <= MemoryLimits.thumbBytes {
            let thumb = DocThumb(id: UUID(), docId: doc.id, jpeg: jpeg)
            try writeImport(ImportEnvelope(thumb: thumb), id: thumb.id, version: 1, updatedAt: doc.updatedAt)
            importThumbs[thumb.id] = thumb
            doc.thumbId = thumb.id
        } else {
            doc.thumbId = nil
        }
        do {
            try writeImport(ImportEnvelope(document: doc), id: doc.id, version: 1, updatedAt: doc.updatedAt)
        } catch {
            if let thumbId = doc.thumbId { hardDeleteImport(thumbId, queueRemote: false) }
            throw error
        }
        importDocs[doc.id] = doc
        importChanged()
        schedulePush()
        return doc
    }

    /// Edits a document row (status, title, summary, fact ids, attempts…); bumps `version` and `updatedAt`.
    @discardableResult
    func updateDocument(id: UUID, _ change: (inout MemoryDocument) -> Void) throws -> MemoryDocument {
        try importWriteCheck()
        guard let old = importDocs[id] else { throw MemoryVaultRuleError.notFound }
        var doc = old
        change(&doc)
        doc = Self.clamped(doc)
        doc.version = (importRows[id]?.version ?? old.version) + 1
        doc.updatedAt = max(now, old.updatedAt)
        try writeImport(ImportEnvelope(document: doc), id: id, version: doc.version, updatedAt: doc.updatedAt)
        importDocs[id] = doc
        importChanged()
        schedulePush()
        return doc
    }

    /// Replaces the document's thumb (local only, <= `MemoryLimits.thumbBytes`; larger is dropped, SPEC §2.3).
    func saveThumb(docId: UUID, jpeg: Data?) throws {
        try importWriteCheck()
        guard importDocs[docId] != nil else { throw MemoryVaultRuleError.notFound }
        let old = importDocs[docId]?.thumbId
        var newId: UUID?
        if let jpeg, jpeg.count <= MemoryLimits.thumbBytes {
            let thumb = DocThumb(id: UUID(), docId: docId, jpeg: jpeg)
            try writeImport(ImportEnvelope(thumb: thumb), id: thumb.id, version: 1, updatedAt: now)
            importThumbs[thumb.id] = thumb
            newId = thumb.id
        }
        if old != newId {
            try updateDocument(id: docId) { $0.thumbId = newId }
            if let old { hardDeleteImport(old, queueRemote: false) }
        }
    }

    /// Saves the document's read text (accurate OCR / text layer / page text): sealed with the imported-text rules
    /// and stored MASKED, cut to `MemoryLimits.docTextChars`, sliced like memo transcripts, local only.
    func saveDocumentText(docId: UUID, text: String) throws {
        try importWriteCheck()
        guard importDocs[docId] != nil else { throw MemoryVaultRuleError.notFound }
        let masked = MemorySealer.maskImported(String(text.prefix(MemoryLimits.docTextChars)))
        let slices = Array(MemoTranscriptPart.slices(masked).prefix(MemoryDocument.maxTextParts))
        let t = now
        var ids: [UUID] = []
        for (index, slice) in slices.enumerated() {
            let part = MemoryDocTextPart(id: UUID(), docId: docId, index: index, text: slice, updatedAt: t)
            try writeImport(ImportEnvelope(textPart: part), id: part.id, version: 1, updatedAt: t)
            importTextParts[part.id] = part
            ids.append(part.id)
        }
        let old = importTextParts.values.filter { $0.docId == docId && !ids.contains($0.id) }.map(\.id)
        try updateDocument(id: docId) { $0.textPartIds = ids }
        for id in old { hardDeleteImport(id, queueRemote: false) }
    }

    /// Writes a schedule set and REPLACES its entries (packed into chunk rows: at most
    /// `MemoryLimits.entriesPerChunk` entries and the 8 KB sealed row each). Enforces 20 active sets and 600
    /// active entries (`MemoryVaultError.tooLarge`). `version`/`updatedAt` are the vault's.
    @discardableResult
    func saveSchedule(_ set: ScheduleSet, entries: [ScheduleEntry]) throws -> ScheduleSet {
        try saveSchedule(set, entries: entries, touch: true)
    }

    /// `touch: false` (the latest-note relink): the set's `updatedAt` stays, so a note newer than the set stays newer.
    @discardableResult
    private func saveSchedule(_ set: ScheduleSet, entries: [ScheduleEntry], touch: Bool) throws -> ScheduleSet {
        try importWriteCheck()
        try refuseDeadDocuments(set)
        let clampedEntries = entries.map(Self.clamped)
        if set.status == .active {
            let otherActive = importSets.values.filter { $0.status == .active && $0.id != set.id }
            guard otherActive.count < MemoryLimits.scheduleSetsActive else { throw MemoryVaultError.tooLarge }
            let otherEntries = otherActive.reduce(0) { $0 + (entriesBySet()[$1.id]?.count ?? 0) }
            guard otherEntries + clampedEntries.count <= MemoryLimits.scheduleEntries else { throw MemoryVaultError.tooLarge }
        }
        let t = now
        // Chunks first: a set row never points at entries that were not written.
        let packed = try Self.packEntries(clampedEntries)
        var existing = importChunks.values.filter { $0.setId == set.id }.sorted { $0.index < $1.index }
        var written: [UUID] = []
        for (index, group) in packed.enumerated() {
            let id = index < existing.count ? existing[index].id : UUID()
            let chunk = ScheduleEntryChunk(id: id, setId: set.id, index: index, entries: group, updatedAt: t)
            let version = (importRows[id]?.version ?? 0) + 1
            try writeImport(ImportEnvelope(scheduleChunk: chunk), id: id, version: version, updatedAt: t)
            importChunks[id] = chunk
            written.append(id)
        }
        existing.removeAll { written.contains($0.id) }
        for chunk in existing { hardDeleteImport(chunk.id) }
        let saved = try writeSet(set, entries: clampedEntries, at: t, touch: touch)
        importChanged()
        schedulePush()
        return saved
    }

    /// Writes a set row only (rename, week 1, hidden groups, status, Restore); its entries stay.
    @discardableResult
    func saveScheduleSet(_ set: ScheduleSet) throws -> ScheduleSet {
        try importWriteCheck()
        try refuseDeadDocuments(set)
        let entries = entriesBySet()[set.id] ?? []
        if set.status == .active, importSets[set.id]?.status != .active {
            let otherActive = importSets.values.filter { $0.status == .active && $0.id != set.id }
            guard otherActive.count < MemoryLimits.scheduleSetsActive else { throw MemoryVaultError.tooLarge }
            let otherEntries = otherActive.reduce(0) { $0 + (entriesBySet()[$1.id]?.count ?? 0) }
            guard otherEntries + entries.count <= MemoryLimits.scheduleEntries else { throw MemoryVaultError.tooLarge }
        }
        let saved = try writeSet(set, entries: entries, at: now)
        importChanged()
        schedulePush()
        return saved
    }

    /// The Memory page's entry editor (P2): replaces the entries with these ids inside the set (new ids are added).
    /// "Looks right" and edits arrive here already marked (`check` cleared / `edited`).
    func saveScheduleEntries(setId: UUID, _ changed: [ScheduleEntry]) throws {
        try importWriteCheck()
        guard let set = importSets[setId] else { throw MemoryVaultRuleError.notFound }
        var entries = entriesBySet()[setId] ?? []
        for entry in changed {
            if let i = entries.firstIndex(where: { $0.id == entry.id }) { entries[i] = entry } else { entries.append(entry) }
        }
        try saveSchedule(set, entries: entries)
    }

    /// Deletes one entry of a set.
    func deleteScheduleEntry(setId: UUID, entryId: UUID) throws {
        try importWriteCheck()
        guard let set = importSets[setId] else { throw MemoryVaultRuleError.notFound }
        let entries = (entriesBySet()[setId] ?? []).filter { $0.id != entryId }
        try saveSchedule(set, entries: entries)
    }

    /// Deletes a set and its chunks (tombstoned on the backup).
    func deleteScheduleSet(id: UUID) throws {
        try importWriteCheck()
        guard importSets[id] != nil else { throw MemoryVaultRuleError.notFound }
        for chunk in importChunks.values where chunk.setId == id { hardDeleteImport(chunk.id) }
        hardDeleteImport(id)
        importChanged()
        schedulePush()
    }

    /// Deletes a document: its thumb, text parts and original (`onDocumentDeleted`). `alsoDerived` (the Memory
    /// page's default, SPEC §6) also deletes the facts that came from it and the sets only it produced; otherwise
    /// they stay and the sets just lose the document id.
    func deleteDocument(id: UUID, alsoDerived: Bool) throws {
        try importWriteCheck()
        guard let doc = importDocs[id] else { throw MemoryVaultRuleError.notFound }
        if let thumbId = doc.thumbId { hardDeleteImport(thumbId, queueRemote: false) }
        for part in importTextParts.values where part.docId == id { hardDeleteImport(part.id, queueRemote: false) }
        for set in importSets.values where set.documentIds.contains(id) || set.id == doc.scheduleSetId {
            let others = set.documentIds.filter { $0 != id }
            if alsoDerived, others.isEmpty {
                for chunk in importChunks.values where chunk.setId == set.id { hardDeleteImport(chunk.id) }
                hardDeleteImport(set.id)
            } else if set.documentIds.contains(id) {
                var changed = set
                changed.documentIds = others
                _ = try? writeSet(changed, entries: entriesBySet()[set.id] ?? [], at: now)
            }
        }
        if alsoDerived {
            // Review fix: a fact linked to several documents of one job goes only with the last of them.
            for record in all.values where record.linkedDocumentIds.contains(id) {
                let others = record.linkedDocumentIds.filter { $0 != id && importDocs[$0] != nil }
                if others.isEmpty {
                    hardDelete(record.id)
                } else {
                    var moved = record
                    moved.documentId = others[0]
                    moved.documentIds = others.count > 1 ? others : nil
                    moved.version += 1
                    moved.updatedAt = max(now, record.updatedAt)
                    if (try? write(MemoryEnvelope(record: moved), id: moved.id, version: moved.version, updatedAt: moved.updatedAt)) != nil {
                        all[moved.id] = moved
                    }
                }
            }
        }
        hardDeleteImport(id)
        publish()
        importChanged()
        schedulePush()
        for hook in onDocumentDeleted { hook(id) }
    }

    /// The latest-note link (SPEC §5.6) over every active set: `link` is P3's `ScheduleNoteLink.link` (passed in, so
    /// this file stays independent of the resolver). Only sets whose entries changed are rewritten. Run at import, at
    /// every auto-learner save and at unlock (call sites: the importer, and the integrator for the other two).
    func relinkScheduleNotes(_ link: ([ScheduleEntry], Date, [MemoryRecord]) -> [ScheduleEntry]) {
        guard importReady else { return }
        let notes = records.filter { $0.source == .autoLearned }
        let bySet = entriesBySet()
        var changed = false
        for set in importSets.values where set.status == .active {
            let entries = bySet[set.id] ?? []
            let linked = link(entries, set.updatedAt, notes)
            guard linked != entries else { continue }
            if (try? saveSchedule(set, entries: linked, touch: false)) != nil { changed = true }
        }
        if changed { importChanged() }
    }

    // MARK: Internals (same file: the vault's private state)

    func importWriteCheck() throws {
        guard state == .ready else { throw state == .locked ? MemoryVaultError.locked : MemoryVaultError.storeUnavailable }
        guard !readOnly else { throw MemoryVaultRuleError.readOnly }
        guard !forgetEverythingPending, importStore != nil, importKey != nil else { throw MemoryVaultError.storeUnavailable }
    }

    /// Review fix: a set may not gain a document id that is not stored (a read finishing after its document was
    /// deleted or wiped). Ids the stored set already carries are left alone (a backup pull may bring a set first).
    private func refuseDeadDocuments(_ set: ScheduleSet) throws {
        let known = Set(importSets[set.id]?.documentIds ?? [])
        for id in set.documentIds where importDocs[id] == nil && !known.contains(id) {
            throw MemoryVaultRuleError.notFound
        }
    }

    private func writeSet(_ set: ScheduleSet, entries: [ScheduleEntry], at t: Date, touch: Bool = true) throws -> ScheduleSet {
        var saved = set
        saved.label = String(saved.label.prefix(ScheduleEntry.titleChars))
        if saved.weekdayCoverage.isEmpty {
            saved.weekdayCoverage = Array(Set(entries.compactMap(\.weekday))).sorted()
        }
        saved.version = (importRows[set.id]?.version ?? 0) + 1
        saved.updatedAt = touch ? max(t, importSets[set.id]?.updatedAt ?? set.updatedAt) : (importSets[set.id]?.updatedAt ?? set.updatedAt)
        try writeImport(ImportEnvelope(scheduleSet: saved), id: saved.id, version: saved.version, updatedAt: saved.updatedAt)
        importSets[saved.id] = saved
        return saved
    }

    private func entriesBySet() -> [UUID: [ScheduleEntry]] {
        var out: [UUID: [ScheduleEntry]] = [:]
        for chunk in importChunks.values.sorted(by: { $0.index < $1.index }) {
            out[chunk.setId, default: []].append(contentsOf: chunk.entries)
        }
        return out
    }

    /// Encrypts and writes one import row. Documents, sets and chunks are queued for the backup; thumbs and text
    /// parts never are.
    fileprivate func writeImport(_ envelope: ImportEnvelope, id: UUID, version: Int, updatedAt: Date) throws {
        guard let deps, let key = importKey, let store = importStore else { throw MemoryVaultError.locked }
        let blob = try MemoryCrypto.sealImport(envelope, id: id, version: version, binding: deps.workspaceBinding, key: key)
        var row = importRows[id] ?? MemoryBlobRow(id: id, version: version, updatedAt: updatedAt, blob: blob, backupDoc: nil, dirty: false)
        row.version = version
        row.updatedAt = updatedAt
        row.blob = blob
        row.dirty = envelope.isBackedUp
        try store.upsert(row)
        importRows[id] = row
    }

    fileprivate func loadImportRows(key: SymmetricKey?, binding: String) -> MemoryImportLoad? {
        var load = MemoryImportLoad()
        guard let store = importStore, let key else { return load }
        // A store that cannot be opened holds no rows this launch (imports stay off); it is not an authentication
        // failure, so the main vault still unlocks.
        guard let stored = try? store.allRows() else { return load }
        for row in stored {
            guard let opened = try? MemoryCrypto.openImport(row.blob, id: row.id, version: row.version, binding: binding, key: key) else {
                return nil
            }
            guard case .envelope(let envelope) = opened else {
                load.opaque[row.id] = row
                continue
            }
            load.rows[row.id] = row
            if let d = envelope.document { load.documents[d.id] = d }
            if let t = envelope.thumb { load.thumbs[t.id] = t }
            if let p = envelope.textPart { load.textParts[p.id] = p }
            if let s = envelope.scheduleSet { load.sets[s.id] = s }
            if let c = envelope.scheduleChunk { load.chunks[c.id] = c }
        }
        return load
    }

    fileprivate func applyLoadedImport(_ load: MemoryImportLoad) {
        importRows = load.rows
        importDocs = load.documents
        importThumbs = load.thumbs
        importTextParts = load.textParts
        importSets = load.sets
        importChunks = load.chunks
        opaqueImport = load.opaque
    }

    fileprivate func isBackedUpImport(_ id: UUID) -> Bool {
        importDocs[id] != nil || importSets[id] != nil || importChunks[id] != nil
    }

    fileprivate func resetImportBackupDocs(markDirty: Bool) {
        for (id, var row) in importRows where isBackedUpImport(id) && (row.backupDoc != nil || markDirty) {
            row.backupDoc = nil
            row.dirty = markDirty
            try? importStore?.upsert(row)
            importRows[id] = row
        }
    }

    fileprivate func hardDeleteImport(_ id: UUID, queueRemote: Bool = true) {
        try? importStore?.delete(id: id)
        if queueRemote, let doc = (importRows[id] ?? opaqueImport[id])?.backupDoc { pendingDocDeletes.append(doc) }
        importRows[id] = nil
        importDocs[id] = nil
        importThumbs[id] = nil
        importTextParts[id] = nil
        importSets[id] = nil
        importChunks[id] = nil
        opaqueImport[id] = nil
        if backupRefused.contains(id) { var set = backupRefused; set.remove(id); setBackupRefused(set) }
    }

    /// A tombstone for an import row (or an opaque row): true when it was one of ours.
    fileprivate func applyImportTombstone(doc: String, deletedAt: Date) -> Bool {
        if let (id, row) = importRows.first(where: { $0.value.backupDoc == doc }) {
            if row.updatedAt <= deletedAt {
                hardDeleteImport(id, queueRemote: false)
            } else {
                var updated = row
                updated.backupDoc = nil
                updated.dirty = true
                try? importStore?.upsert(updated)
                importRows[id] = updated
            }
            importChanged()
            return true
        }
        if let (id, _) = opaqueImport.first(where: { $0.value.backupDoc == doc }) {
            hardDeleteImport(id, queueRemote: false)
            return true
        }
        if let (id, _) = opaqueMain.first(where: { $0.value.backupDoc == doc }) {
            try? deps?.store.delete(id: id)
            opaqueMain[id] = nil
            return true
        }
        return false
    }

    /// Newest wins, like `applyRemote`, for an import-store row from the backup.
    @discardableResult
    fileprivate func applyRemoteImport(_ envelope: ImportEnvelope, id: UUID, version: Int, doc: String) -> Bool {
        // F2-8: deleted on this phone: nothing to write, and not a skip (the tombstone follows).
        if docDeletedLocally(doc) { return true }
        let remoteUpdated = envelope.updatedAt ?? .distantPast
        if let local = importRows[id] {
            let remoteWins = version > local.version || (version == local.version && remoteUpdated > local.updatedAt)
            guard remoteWins else {
                if local.backupDoc == nil {
                    var row = local
                    row.backupDoc = doc
                    try? importStore?.upsert(row)
                    importRows[id] = row
                }
                return true
            }
        }
        do {
            try writeImport(envelope, id: id, version: version, updatedAt: remoteUpdated)
        } catch {
            return false
        }
        if var row = importRows[id] {
            row.backupDoc = doc
            row.dirty = false
            try? importStore?.upsert(row)
            importRows[id] = row
        }
        if let d = envelope.document { importDocs[id] = d }
        if let s = envelope.scheduleSet { importSets[id] = s }
        if let c = envelope.scheduleChunk { importChunks[id] = c }
        importChanged()
        return true
    }

    /// A backup item that authenticated but this build cannot read: kept on disk under the local key (re-sealed,
    /// same plaintext), never loaded, never pushed (SPEC §2.1 rule 3). A row this phone already knows is left alone.
    @discardableResult
    fileprivate func keepRemoteOpaque(_ sealed: Data, id: UUID, version: Int, doc: String, updatedAt: Date?, pulledWith key: SymmetricKey,
                                      intoImport: Bool) -> Bool {
        guard let deps else { return false }
        if docDeletedLocally(doc) { return true }   // F2-8
        guard rows[id] == nil, importRows[id] == nil else { return true }
        guard let localKey = intoImport ? importKey : dataKey,
              let plain = try? MemoryCrypto.openRaw(sealed, id: id, version: version, binding: deps.workspaceBinding, key: key),
              let blob = try? MemoryCrypto.sealRaw(plain, id: id, version: version, binding: deps.workspaceBinding, key: localKey)
        else { return false }
        let row = MemoryBlobRow(id: id, version: version, updatedAt: updatedAt ?? now, blob: blob, backupDoc: doc, dirty: false)
        if intoImport {
            guard let store = importStore, (try? store.upsert(row)) != nil else { return false }
            opaqueImport[id] = row
        } else {
            guard (try? deps.store.upsert(row)) != nil else { return false }
            opaqueMain[id] = row
        }
        opaqueRowCount = opaqueMain.count + opaqueImport.count
        return true
    }

    /// Replaced sets older than 30 days go (with their chunks).
    fileprivate func sweepReplacedSets() {
        let t = now
        var changed = false
        for set in importSets.values where set.status == .replaced {
            guard let at = set.replacedAt, t.timeIntervalSince(at) >= Self.replacedKeepSeconds else { continue }
            for chunk in importChunks.values where chunk.setId == set.id { hardDeleteImport(chunk.id) }
            hardDeleteImport(set.id)
            changed = true
        }
        if changed { schedulePush() }
    }

    /// Republishes the import state and tells the import owners.
    fileprivate func importChanged() {
        publishImport()
        for hook in onImportChanged { hook() }
    }

    fileprivate func publishImport() {
        // Wipe fixes (the skeptic's should-fix): Forget everything's Undo window hides the documents and the timetable (the
        // readers' copy with them), as `publish` hides notes, people and memos, until Undo or the wipe.
        let windowOpen = forgetEverythingPending
        let docs = windowOpen ? [] : importDocs.values.sorted { $0.createdAt > $1.createdAt }
        if docs != documents { documents = docs }
        var snapshot = ScheduleSnapshot()
        if !windowOpen {
            snapshot.sets = importSets.values.sorted { $0.createdAt < $1.createdAt }
            snapshot.entries = entriesBySet()
        }
        if snapshot != scheduleSnapshot {
            scheduleSnapshot = snapshot
            scheduleBox.set(snapshot)
        }
        let opaque = opaqueMain.count + opaqueImport.count
        if opaque != opaqueRowCount { opaqueRowCount = opaque }
    }

    // MARK: Pure helpers (T9)

    /// Packs entries into chunk groups: at most `MemoryLimits.entriesPerChunk` each and a sealed row within
    /// `MemoryLimits.backupBlobBytes` (worst-case fields make more, smaller chunks; SPEC §2.4 "40 per row" is the
    /// ceiling, not a promise).
    nonisolated static func packEntries(_ entries: [ScheduleEntry]) throws -> [[ScheduleEntry]] {
        let encoder = MemoryCrypto.encoder
        let probe = ScheduleEntryChunk(id: UUID(), setId: UUID(), index: 0, entries: [], updatedAt: Date(timeIntervalSince1970: 1_900_000_000))
        let base = try MemoryCrypto.sealedImportSize(ImportEnvelope(scheduleChunk: probe))
        // Headroom for the index digits and the date's encoding.
        let budget = MemoryLimits.backupBlobBytes - base - 32
        var groups: [[ScheduleEntry]] = []
        var current: [ScheduleEntry] = []
        var size = 0
        for entry in entries {
            let cost = try encoder.encode(entry).count + 1
            if !current.isEmpty, current.count >= MemoryLimits.entriesPerChunk || size + cost > budget {
                groups.append(current)
                current = []
                size = 0
            }
            current.append(entry)
            size += cost
        }
        if !current.isEmpty { groups.append(current) }
        return groups
    }

    /// Field caps of a document row (SPEC §2.3).
    nonisolated static func clamped(_ document: MemoryDocument) -> MemoryDocument {
        var d = document
        d.title = String(d.title.prefix(MemoryDocument.titleChars))
        d.summary = d.summary.map { String($0.prefix(MemoryDocument.summaryChars)) }
        d.url = d.url.flatMap { $0.count <= MemoryDocument.urlChars ? $0 : nil }
        d.factIds = Array(d.factIds.prefix(MemoryDocument.maxFactIds))
        d.textPartIds = Array(d.textPartIds.prefix(MemoryDocument.maxTextParts))
        d.kindGuess = d.kindGuess.map { String($0.prefix(24)) }
        d.statusLine = d.statusLine.map { String($0.prefix(80)) }
        d.mime = d.mime.map { String($0.prefix(80)) }
        d.importOrigin = String(d.importOrigin.prefix(16))
        return d
    }

    /// Field caps of an entry (SPEC §2.4, §4.4).
    nonisolated static func clamped(_ entry: ScheduleEntry) -> ScheduleEntry {
        var e = entry
        e.title = String(e.title.prefix(ScheduleEntry.titleChars))
        e.shortTitle = e.shortTitle.map { String($0.prefix(ScheduleEntry.shortTitleChars)) }
        e.kind = e.kind.map { String($0.prefix(40)) }
        e.location = e.location.map { String($0.prefix(ScheduleEntry.locationChars)) }
        e.notes = e.notes.map { String($0.prefix(ScheduleEntry.notesChars)) }
        e.group = e.group.map { String($0.prefix(groupChars)) }
        e.weeksText = e.weeksText.map { String($0.prefix(weeksTextChars)) }
        e.weeks = e.weeks.map { Array($0.prefix(entryWeeksMax)) }
        e.dateRanges = e.dateRanges.map { Array($0.prefix(entryRangesMax)) }
        e.dates = e.dates.map { Array($0.prefix(entryDatesMax)) }
        return e
    }
}
