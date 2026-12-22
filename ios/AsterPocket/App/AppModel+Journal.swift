// s1023 journal (J1-J4; docs/s1023/journal-design.md §6, §8-§10): wiring the conversation journal into the app. Owner:
// journal track (this file only; AppModel.swift gets one-line calls).
//
// - `wireJournal()` once at init: the journal (Documents/conversations) behind History and the ToolRouter, the probe
//   observer, the vault's forget / Undo hooks (critique C13: no wipe hook; Forget everything reaches the journal only
//   through "also History" -> Clear all), the sealed-value snapshots and the app notifications. Never under XCTest
//   (critique C19).
// - `applyJournalSettings()` on every settings change: on while `ConversationJournalPolicy.enabled`; with memory or the
//   vault off the archive can never open, so the History-only backfill runs from here (s1023 review: unless an archive
//   from before is on the phone; it holds the forgotten notes' shapes, so History waits for it).
// - `journalArchiveUnlocked(_:)` after the archive replayed its queued deletes (critique C10a): the archive backfill.
// Nothing here is hardware-verified.

import Foundation

extension AppModel {
    func wireJournal() {
        guard !ConversationJournal.runningUnderTests, history.journal == nil else { return }
        let journal = ConversationJournal(log: log)
        history.journal = journal
        tools.journal = journal
        history.probeLog = log
        journal.attach(to: log)
        journal.offRecordNow = { [weak self] in self?.conversation.offRecord ?? false }
        journal.memoryOnVault = { [weak self] in self?.conversation.memoryOnVault ?? false }
        journal.headerContext = { [weak self] in self?.journalHeaderContext() ?? JournalHeaderContext() }
        // The Privacy row and the Developer section read the count through `journalPrivacy`.
        journal.onCountChanged = { [weak self] in self?.objectWillChange.send() }
        journal.sealedSources = { [weak self] in
            guard let self else { return JournalSealedSources() }
            return JournalSealedSources(records: self.vault.records, memos: self.vault.memos,
                                        transcript: self.tools.memoryEngine?.transcriptSealedValues ?? [])
        }
        vault.onForget.append { [weak journal] record in journal?.forgetNote(record) }
        vault.onUndoForget.append { [weak journal] record in journal?.undoForgetNote(record) }
        journal.watch(vault: vault)
        journal.observeApp()
        journal.enabled = ConversationJournalPolicy.enabled(settings.experience)
        journal.store.logState(retention: settings.experience.historyRetention.rawValue)
    }

    func applyJournalSettings() {
        guard let journal = history.journal else { return }
        let x = settings.experience
        journal.enabled = ConversationJournalPolicy.enabled(x)
        // With memory or the vault off the archive never opens: History alone is written once. With both on, the History
        // pass waits for the archive and runs merged with it (a forgotten line never comes back through History). s1023
        // review: so it does while an archive from before is on the phone (its forgotten notes' shapes are inside).
        if journal.enabled,
           ConversationJournalPolicy.historyOnlyBackfill(x, archiveOnDisk: MemoryTranscriptArchive.storedStateExists()) {
            journal.backfill(archive: nil, history: history)
        } else if journal.enabled {
            journal.store.noteBackfillDeferred()
        }
    }

    /// After `MemoryTranscriptArchive.unlock()` and `replayPending()` (deletes and off-the-record requests made while the
    /// archive was closed are applied first, critique C10a).
    func journalArchiveUnlocked(_ archive: MemoryTranscriptArchive) {
        // A locked or failed archive is not a History-only configuration: the merged pass waits for a later unlock.
        guard archive.state == .ready else { return }
        history.journal?.backfill(archive: archive, history: history)
    }

    /// Developer › "Delete the conversation journal".
    func deleteConversationJournal() {
        history.journal?.deleteAll()
        log.log("journal_delete_requested", data: ["source": "developer"])
    }

    /// The Privacy row (critique C14a): shown while the journal is on or still holds files.
    var journalPrivacy: (on: Bool, conversations: Int) {
        (history.journal?.enabled ?? false, history.journal?.conversationCount ?? 0)
    }

    private func journalHeaderContext() -> JournalHeaderContext {
        let x = settings.experience
        let settingsBlock: JournalFields = [
            "memory": .bool(x.memoryEnabled), "memory_path": .string(String(describing: tools.memoryPath)),
            "remember_everything": .bool(x.memoryAutoActive), "vad": .string(settings.vad.rawValue),
            "quiet": .bool(x.quietMode), "lens_v2": .bool(x.flagLensV2),
            "camera": .bool(x.glassesCamera && x.flagGlassesCamera), "history": .string(x.historyRetention.rawValue),
        ]
        return JournalHeaderContext(build: ConversationJournal.buildFields(), device: ConversationJournal.deviceFields(),
                                    settings: settingsBlock)
    }
}
