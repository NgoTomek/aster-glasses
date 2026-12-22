// Patch M5 import wiring (docs/memory-import-m5/SPEC.md rev 2 §2.1, §3.5, §7). Owner P5. App-only.
//
// `startMemoryImport()` attaches the import store (`Application Support/Memory/import.sqlite`) to the vault, creates
// the encrypted originals store, and configures `MemoryImporter.shared` (the read route, the flags, the wipe hooks).
// Step 6 (integrator) calls it right after `startMemoryVault()` (before the unlock task runs, so the first unlock reads
// both stores) and calls `resumeMemoryImport()` at app start / sync / glasses-session start. The importer's schedule
// seams are wired here to P3's `ScheduleMerge.apply` and `ScheduleNoteLink.link`. Nothing here logs text.

import Foundation

extension AppModel {
    /// Hooks are registered once per process (the vault outlives settings changes).
    private static var memoryImportHooked = false
    private static var memoryDocStore: MemoryDocStore?

    func startMemoryImport() {
        let directory = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory).appendingPathComponent("Memory", isDirectory: true)
        vault.attachImportStore(MemorySQLiteStore(directory: directory, fileName: MemorySQLiteStore.importFileName))
        let vault = self.vault
        let docs = Self.memoryDocStore ?? MemoryDocStore(key: { [weak vault] in vault?.docsKey })
        Self.memoryDocStore = docs
        if !Self.memoryImportHooked {
            Self.memoryImportHooked = true
            // Forget everything: originals go with the stores (the inbox and its keys are P1's hook).
            vault.onWipe.append { docs.wipe() }
            // Review fix: the importer's decrypted originals, PDF passwords, zones, groups and queue go too.
            vault.onWipe.append { MemoryImporter.shared.reset() }
            vault.onDocumentDeleted.append { docs.delete(docId: $0) }
        }
        let log = self.log
        let importer = MemoryImporter.shared
        var environment = importer.env ?? MemoryImporter.Environment(
            vault: vault, docs: docs, memoryPathIsVault: { false }, flagOn: { false })
        environment.vault = vault
        environment.docs = docs
        environment.memoryPathIsVault = { [weak self] in self?.memoryPath == .vault }
        environment.flagOn = { [weak self] in self?.settings.experience.flagMemoryImport ?? false }
        environment.read = { [weak self] body in
            guard let self else { throw AsterAPIError.transport("gone") }
            return try await self.api.memoryImport(body)
        }
        environment.log = { event, data in log.log(event, data: data) }
        // P3's merge (SPEC §4.6) and latest-note link (§5.6) behind the importer's seams.
        environment.applySchedule = { Self.mergeSchedule($0, $1) }
        environment.linkNotes = { [weak vault] _ in vault?.relinkScheduleNotes(Self.linkScheduleNotes) }
        // Step 6 (integrator): a changed schedule republishes the lens list and the Memory page.
        environment.onScheduleChanged = { [weak self] in self?.importStoreChanged() }
        // Step 6 (SPEC §3.3): an unreadable glasses photo -> "Couldn't read that photo · Try closer" once on the lens
        // (nothing spoken). A lens that cannot take a card now drops it (logged).
        environment.onUnreadableGlassesPhoto = { [weak self] _ in
            guard let self else { return }
            let parts = MemoryImportCopy.unreadableLens.components(separatedBy: " \u{00B7} ")
            Task { @MainActor in
                let result = await self.lensController.presentAppCard(
                    .problem(glyph: .iCircle, fact: parts.first ?? MemoryImportCopy.unreadableLens, wayOut: parts.count > 1 ? parts[1] : ""),
                    rail: nil)
                self.log.log("memory_import_unreadable_lens", data: ["sent": .bool(result.sent)])
            }
        }
        importer.configure(environment)
    }

    /// `ScheduleMerge.apply` (P3) as the importer's `ImportScheduleApplier`: every changed set with its entries.
    static func mergeSchedule(_ snapshot: ScheduleSnapshot, _ incoming: ImportScheduleIncoming) -> ImportScheduleWrite {
        let result = ScheduleMerge.apply(ScheduleImport(set: incoming.set, entries: incoming.entries, replacesSetId: incoming.replacesSetId,
                                                        weeklyPattern: incoming.weeklyPattern, importedAt: incoming.importedAt,
                                                        joinSetId: incoming.jobSetId), to: snapshot)
        var write = ImportScheduleWrite()
        for id in result.changedSetIds {
            guard let set = result.snapshot.sets.first(where: { $0.id == id }) else { continue }
            write.sets.append(set)
            write.entries[id] = result.snapshot.entries[id] ?? []
        }
        return write
    }

    /// `ScheduleNoteLink.link` (P3) over the vault's automatic notes, masked (a sealed value never reaches the lens).
    static func linkScheduleNotes(_ entries: [ScheduleEntry], _ setUpdatedAt: Date, _ records: [MemoryRecord]) -> [ScheduleEntry] {
        ScheduleNoteLink.link(entries: entries, setUpdatedAt: setUpdatedAt,
                              notes: records.map { ScheduleNote(id: $0.id, text: $0.maskedText, createdAt: $0.createdAt,
                                                                autoLearned: $0.source == .autoLearned) })
    }

    /// The Memory page's Restore (Replaced, 30 days) through P3's `ScheduleMerge.restore`.
    func restoreScheduleSet(_ setId: UUID) -> Bool {
        guard let result = ScheduleMerge.restore(setId, in: vault.scheduleSnapshot, now: Date()) else { return false }
        // The set leaving `active` first, so the caps count the new state.
        let changed = result.snapshot.sets.filter { result.changedSetIds.contains($0.id) }
        for set in changed.filter({ $0.status != .active }) + changed.filter({ $0.status == .active }) {
            guard (try? vault.saveScheduleSet(set)) != nil else { return false }
        }
        return true
    }

    /// Reads documents whose backoff elapsed (app start, sync, glasses-session start; Step 6 call sites).
    func resumeMemoryImport() {
        MemoryImporter.shared.resume()
        // Originals over 1 GB: the oldest go; their documents keep every row.
        guard let docs = Self.memoryDocStore, vault.importReady else { return }
        for id in docs.prune() {
            _ = try? vault.updateDocument(id: id) { $0.originalStored = false }
        }
    }
}
