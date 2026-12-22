// AppModel memory v2 lifecycle (docs/memory/BUILD_PLAN.md §6 M1). Owner: M1 (this file only;
// AppModel.swift stays the coordinator's). Called from AppModel at launch, at every call start
// (cold -> warm) and whenever settings change.
//
// - Does nothing unless `flagMemoryVault` is on (S4a dark). With it on: configure the vault
//   (Keychain key store, SQLite store, AsterAPI backup transport), unlock, and keep a READ-ONLY
//   import copy of the server notes. Server notes are untouched until the migration screen.
// - `flagMemoryV2` (S4c) additionally drives migration (`vault.migration`), which the Memory
//   screens (M4) present; `memoryPath` flips to `.vault` only after `migrate-out` succeeds.
// - Sync runs at app start and call start, detached, never on the turn path (P7).
// - Logs counts, states and codes only (ProbeLog events `memory_vault_*`); never note text.
// Nothing here has run on a phone in a pocket or on glasses.

import Foundation
import UIKit

extension AppModel {
    /// Keeps the protected-data observer for the life of the app (one AppModel per process).
    private static var memoryProtectedDataObserver: NSObjectProtocol?
    private static let memoryBindingKey = "aster.memory.v2.binding"

    func startMemoryVault() {
        wireMemo()
        applyMemoryEmbeddings()
        applyPatchA2TurnTaking()
        let experience = settings.experience
        guard experience.memoryEnabled, experience.flagMemoryVault else {
            if vault.state != .off { vault.lockDown() }
            return
        }
        guard let binding = memoryWorkspaceBinding() else {
            // Not paired: the vault waits; with v2 on the Memory tab says "Pair again …".
            if experience.flagMemoryV2 { vault.setMigrationNeedsPairing() }
            log.log("memory_vault_waiting", data: ["reason": "not_paired"])
            return
        }
        if !vault.isConfigured {
            let directory = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory).appendingPathComponent("Memory", isDirectory: true)
            vault.configure(MemoryVault.Dependencies(keys: KeychainMemoryKeyStore(),
                                                     store: MemorySQLiteStore(directory: directory),
                                                     backup: AsterMemoryBackupTransport(api: api),
                                                     workspaceBinding: binding))
            observeProtectedData()
        }
        (vault.backupTransport as? AsterMemoryBackupTransport)?.api = api
        wireMemoryLearner()
        Task { await self.unlockAndRefreshMemory() }
    }

    // MARK: Patch A2 (owner X1; PATCH_A2_PLAN §2 M0, M1, M9)

    /// Patch A2 M9: an install still on the old `server300` default moves to Patient once (Personal use).
    /// A later choice in Settings sticks.
    func applyPatchA2TurnTaking() {
        guard settings.experience.personalUse, !settings.experience.turnTakingMigrated else { return }
        let before = settings.vad
        var s = settings
        s.vad = TurnTaking.migrated(before)
        s.experience.turnTakingMigrated = true
        settings = s
        log.log("settings_turn_taking_migrated", data: ["from": .string(before.rawValue), "to": .string(s.vad.rawValue)])
    }

    /// The encrypted conversation archive and the automatic learner (one per process), wired to History
    /// and the conversation. Idempotent; refreshes the server extractor's API (it changes with the base URL).
    func wireMemoryLearner() {
        let learner: MemoryAutoLearner
        if let existing = conversation.memoryLearner {
            learner = existing
        } else {
            let archive = MemoryTranscriptArchive()
            archive.configure(keys: KeychainMemoryKeyStore())
            learner = MemoryAutoLearner(archive: archive, vault: vault)
            learner.onDevice = MemoryOnDevice.make()
            learner.log = { [weak self] event, data in self?.log.log(event, data: data) }
            learner.onLearned = { [weak self] _ in
                self?.conversation.refreshLensMemory()
                // Patch M5 Step 6 (SPEC §5.6): a new automatic note may be a timetable entry's latest value.
                self?.relinkScheduleNotesNow()
            }
            history.onLine = { [weak learner] id, started, line in
                let archived = MemoryTranscriptLine(id: line.id, speaker: line.speaker == .you ? .you : .aster, text: line.text, at: line.at)
                learner?.lineAppended(conversation: id, startedAt: started, line: archived, addressed: line.addressed)
            }
            history.onEnded = { [weak learner] id in learner?.conversationEnded(id) }
            history.onForgotten = { [weak learner] ids in learner?.forgetConversations(ids) }
            history.onOffRecord = { [weak learner] id in learner?.offRecord(id) }
            conversation.memoryLearner = learner
        }
        learner.server = memoryServerExtractor(learner)
        learner.enabled = settings.experience.memoryAutoActive && settings.experience.flagMemoryVault
        learner.preferOnDevice = settings.experience.flagMemoryExtractOnDevice
    }

    /// Patch M2 C15 (FIX_PLAN B5 phone half): the server extractor, with Apple's on-device model taking the
    /// same batch at once after a server timeout / transport / 5xx failure (on every trigger, pause included).
    func memoryServerExtractor(_ learner: MemoryAutoLearner) -> MemoryExtracting {
        let probe = log
        return FallbackMemoryExtractor(primary: ServerMemoryExtractor(api: api), fallback: learner.onDevice,
                                       log: { event, data in probe.log(event, data: data) })
    }

    /// After the vault unlocks: the archive opens with it, and batches left from earlier runs retry.
    private func unlockMemoryArchive() {
        guard let learner = conversation.memoryLearner else { return }
        learner.archive.unlock()
        log.log("memory_archive_unlock", data: ["state": .string(String(describing: learner.archive.state)),
                                                "conversations": .int(learner.archive.transcripts.count),
                                                "lines": .int(learner.archive.totalLines)])
        learner.replayPending()
        // s1023 J3: after the queued deletes are replayed (critique C10a), the archive's conversations go into the journal once.
        journalArchiveUnlocked(learner.archive)
        learner.retryPending()
    }

    /// Patch A2 M0 (founder decision F-A2-1: phone only, changeable later in Settings › Memory): with
    /// Personal use and automatic memory, the migration runs by itself instead of waiting on the screen.
    private func autoMigrateIfWanted(notes: Int) async {
        let x = settings.experience
        guard x.personalUse, x.memoryAutoActive, x.flagMemoryV2 else { return }
        do {
            try await runMemoryMigration(backup: .phoneOnly)
            log.log("memory_auto_migrate", data: ["notes": .int(notes), "ok": true])
            unlockMemoryArchive()
        } catch {
            log.log("memory_auto_migrate", data: ["notes": .int(notes), "ok": false, "code": .string(Self.memoryErrorCode(error))])
        }
    }

    func memoryCallStarted() {
        wireMemo()
        // Patch M5 Step 6: conversation start drains the share inbox and resumes due reads.
        patchM5ConversationStarted()
        if let learner = conversation.memoryLearner { learner.server = memoryServerExtractor(learner) }
        guard settings.experience.memoryEnabled, settings.experience.flagMemoryVault else { return }
        (vault.backupTransport as? AsterMemoryBackupTransport)?.api = api
        guard vault.state == .ready else {
            if vault.isConfigured { Task { await self.unlockAndRefreshMemory() } }
            return
        }
        if case .done = vault.migration {
            Task { await self.syncMemory(reason: "call_start") }
        }
    }

    func memorySettingsChanged() {
        applyMemoryEmbeddings()
        let experience = settings.experience
        if let learner = conversation.memoryLearner {
            learner.enabled = experience.memoryAutoActive && experience.flagMemoryVault
            learner.preferOnDevice = experience.flagMemoryExtractOnDevice
        }
        if !experience.memoryEnabled || !experience.flagMemoryVault {
            conversation.memoryLearner?.archive.lockDown()
            if vault.state != .off {
                vault.lockDown()
                // Wipe fixes (the skeptic's should-fix): the lens's projection of the notes (exact text) leaves RAM with them.
                lensController.updateMemory([])
                log.log("memory_vault_locked_down", data: ["memory": .bool(experience.memoryEnabled),
                                                           "flag": .bool(experience.flagMemoryVault)])
            }
            return
        }
        if vault.state == .off || !vault.isConfigured { startMemoryVault() }
    }

    /// Additive (M1): runs the migration from the migration screen (M4, §7.2). Fetches the notes
    /// fresh, plans, migrates; on `notes_changed` re-imports once and retries (§12 step 5).
    func runMemoryMigration(backup mode: MemoryBackupMode) async throws {
        for attempt in 0..<2 {
            let notes = try await fetchLegacyNotes()
            if notes.memoryMoved {
                // A retry after a lost `migrate-out` answer: the move already committed. Never plan
                // from the (now empty) server list, which would drop the migrated notes.
                if await vault.finishInterruptedMigration(serverSaysMoved: true) {
                    log.log("memory_vault_migration", data: ["ok": true, "resumed": true])
                    return
                }
                log.log("memory_vault_migration", data: ["ok": false, "code": "memory_moved"])
                throw MemoryVaultError.server(code: "memory_moved")
            }
            let plan = vault.planMigration(notes.notes)
            do {
                try await vault.runMigration(plan, backup: mode)
                log.log("memory_vault_migration", data: ["ok": true, "notes": .int(plan.records.count),
                                                         "clips": .int(plan.clips.count), "backup": .string(mode.rawValue)])
                return
            } catch MemoryVaultError.server(let code) where code == "notes_changed" && attempt == 0 {
                log.log("memory_vault_migration", data: ["ok": false, "code": "notes_changed", "retry": true])
                continue
            } catch {
                log.log("memory_vault_migration", data: ["ok": false, "code": .string(Self.memoryErrorCode(error))])
                throw error
            }
        }
    }

    /// Additive (integration): the Memory tab's "Restore from backup" with a typed recovery key
    /// (nil = the iCloud Keychain copy). The restored phone is read-only until `makePrimary()`.
    func restoreMemory(recoveryKey: String?) async throws -> Int {
        (vault.backupTransport as? AsterMemoryBackupTransport)?.api = api
        do {
            let restored = try await vault.restoreFromBackup(recoveryKey: recoveryKey)
            log.log("memory_vault_restore", data: ["ok": true, "items": .int(restored), "typed_key": .bool(recoveryKey != nil)])
            return restored
        } catch {
            log.log("memory_vault_restore", data: ["ok": false, "code": .string(Self.memoryErrorCode(error)),
                                                   "typed_key": .bool(recoveryKey != nil)])
            throw error
        }
    }

    /// Build A voice memos (owner M): the recorder's conversation, vault and transport. Idempotent;
    /// called at launch and at every call start (the API object changes with the base URL).
    func wireMemo() {
        memo.conversation = conversation
        memo.vault = vault
        if let transport = memo.transport as? AsterMemoTransport {
            transport.api = api
        } else {
            memo.transport = AsterMemoTransport(api: api)
        }
        memo.isPaired = { [weak self] in self?.isPaired ?? false }
    }

    /// Build B (O, B-D8): the bge-small hybrid for `recall` while `flagMemoryEmbeddings` is on and
    /// the model is bundled; off (or no model) = keyword v2 alone. Vectors stay in RAM, built from
    /// `maskedText`, never synced or sent anywhere. Idempotent; logs the mode change only.
    func applyMemoryEmbeddings() {
        let wanted = settings.experience.flagMemoryEmbeddings && settings.experience.memoryEnabled
        let isOn = vault.embeddings.embedder != nil
        guard wanted != isOn else { return }
        if vault.embeddings.log == nil {
            let log = self.log
            vault.embeddings.log = { event, data in log.log(event, data: data) }
        }
        let embedder: MemoryCoreMLEmbedder? = wanted ? MemoryCoreMLEmbedder.loadBundled() : nil
        vault.setEmbedder(embedder)
        log.log("memory_embed_mode", data: ["on": .bool(embedder != nil), "wanted": .bool(wanted)])
    }

    // MARK: Private

    private func observeProtectedData() {
        guard Self.memoryProtectedDataObserver == nil else { return }
        Self.memoryProtectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.vault.state == .locked else { return }
                await self.unlockAndRefreshMemory()
            }
        }
    }

    /// The AAD workspace binding: the paired session id, fixed the first time the vault runs so a
    /// later re-pair to the same workspace keeps every row readable.
    private func memoryWorkspaceBinding() -> String? {
        let defaults = UserDefaults.standard
        if let stored = defaults.string(forKey: Self.memoryBindingKey), !stored.isEmpty { return stored }
        guard let session = tokenStore.load()?.sessionId, !session.isEmpty else { return nil }
        defaults.set(session, forKey: Self.memoryBindingKey)
        return session
    }

    private func unlockAndRefreshMemory() async {
        await vault.unlock()
        log.log("memory_vault_unlock", data: ["state": .string(vault.state.rawValue), "items": .int(vault.records.count),
                                              "expired": .int(vault.expired.count)])
        guard vault.state == .ready else { return }
        // Wipe fixes (the skeptic's should-fix): Memory off emptied the lens's projection of the notes; it comes back here.
        conversation.refreshLensMemory()
        unlockMemoryArchive()
        // Patch M5 Step 6 (SPEC §5.6): entries relink to their latest notes at unlock.
        relinkScheduleNotesNow()
        if case .done = vault.migration {
            await syncMemory(reason: "app_start")
            return
        }
        guard isPaired else {
            if settings.experience.flagMemoryV2 { vault.setMigrationNeedsPairing() }
            return
        }
        do {
            let fetched = try await fetchLegacyNotes()
            if fetched.memoryMoved {
                // This phone has no migrated vault but the workspace moved: restore from the
                // encrypted backup when the iCloud Keychain copy of the key is here (§3.3).
                guard settings.experience.flagMemoryV2 else { return }
                // Review fix: THIS phone sent `migrate-out` and its answer was lost (or the app
                // died first). Finish the move here; it stays the main phone, nothing is restored.
                if vault.migrateOutWasSent {
                    let finished = await vault.finishInterruptedMigration(serverSaysMoved: true)
                    log.log("memory_vault_migration", data: ["ok": .bool(finished), "resumed": true])
                    if finished {
                        await syncMemory(reason: "migration_resumed")
                        return
                    }
                }
                if KeychainMemoryKeyStore().hasSyncedCopy() {
                    do {
                        let restored = try await vault.restoreFromBackup(recoveryKey: nil)
                        log.log("memory_vault_restore", data: ["ok": true, "items": .int(restored)])
                        return
                    } catch {
                        log.log("memory_vault_restore", data: ["ok": false, "code": .string(Self.memoryErrorCode(error))])
                    }
                } else {
                    log.log("memory_vault_restore", data: ["ok": false, "code": "needs_key"])
                }
                // The Memory tab offers "Restore with your recovery key" (§3.3).
                vault.setRestoreAvailable(true)
                return
            }
            await vault.importReadOnlyCopy(fetched.notes)
            if settings.experience.flagMemoryV2 { vault.setMigrationAwaitingChoice(count: fetched.notes.count) }
            log.log("memory_vault_import_copy", data: ["notes": .int(fetched.notes.count)])
            await autoMigrateIfWanted(notes: fetched.notes.count)
        } catch let error as AsterAPIError where error.requiresRepair || error.code == "device_required" {
            vault.setMigrationNeedsPairing()
            log.log("memory_vault_import_copy", data: ["ok": false, "code": .string(error.code)])
        } catch {
            log.log("memory_vault_import_copy", data: ["ok": false, "code": .string(Self.memoryErrorCode(error))])
        }
    }

    private func syncMemory(reason: String) async {
        await vault.sync()
        // Patch M5 Step 6: reads whose backoff elapsed resume after a sync.
        resumeMemoryImport()
        log.log("memory_vault_sync", data: ["reason": .string(reason), "items": .int(vault.records.count),
                                            "pending": .int(vault.backup.pendingPushes),
                                            "server_missing": .bool(vault.backup.serverMissing)])
    }

    /// `GET /api/device/assistant`, with each note's server `savedAt` (S0) when present, else the
    /// phone's `aster.memory.savedDates.v1` table (ids and dates only), else nil (§12: no
    /// invented dates).
    private func fetchLegacyNotes() async throws -> (notes: [LegacyNote], memoryMoved: Bool) {
        let device = try api.currentDevice()
        let json = try await api.sendJSON(route: "/api/device/assistant", method: "GET", body: nil, device: device, timeout: 12)
        let moved = json["memoryMoved"]?.boolValue == true
        guard let rows = json["saved"]?.arrayValue, rows.count <= 50 else { throw AsterAPIError.invalidResponse }
        var phoneDates: [String: Date] = [:]
        if let data = UserDefaults.standard.data(forKey: "aster.memory.savedDates.v1"),
           let table = try? JSONDecoder().decode([String: Date].self, from: data) {
            phoneDates = table
        }
        let notes: [LegacyNote] = try rows.map { row in
            guard let id = row["id"]?.stringValue, let text = row["text"]?.stringValue else { throw AsterAPIError.invalidResponse }
            return LegacyNote(id: id, text: text, savedAt: phoneDates[id] ?? AsterAPI.epochDate(row["savedAt"]))
        }
        return (notes, moved)
    }

    static func memoryErrorCode(_ error: Error) -> String {
        switch error {
        case MemoryVaultError.server(let code): return code
        case let api as AsterAPIError: return api.code
        case let vault as MemoryVaultError: return String(describing: vault)
        case let rule as MemoryVaultRuleError: return String(describing: rule)
        default: return "failed"
        }
    }
}
