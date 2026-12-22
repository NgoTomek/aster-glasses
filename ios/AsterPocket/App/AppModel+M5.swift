// Patch M5 Step 6 wiring (integrator; docs/memory-import-m5/BUILD_PLAN.md §4 step 1). App-only.
//
// Connects the six packages at their agreed call sites:
// - P1 inbox -> P5 importer (`InboxDrain.submit`), drained at conversation start too.
// - P5 importer + import store -> P3 `UpcomingSource` (refresh on every schedule change) and P2's Memory page
//   (`MemoryImportPage.shared`: documents, schedule, waiting jobs, Backup full, every action).
// - P3 `UpcomingSource` -> lens (`setV2Events`, day summary), voice context line, `schedule` tool input, wakes ->
//   `conversation.scheduleContextUpdate()`.
// - `recall scope: documents` over the import store (`MemoryDocumentSearch`).
// Nothing here says "Saved": every action returns what the store returned. Logs carry counts only. Nothing here has
// run on the founder's phone or glasses.

import Combine
import Foundation

extension AppModel {
    /// Called once from `init` (before any scene): hooks only, no I/O.
    func wirePatchM5() {
        // Lens: today's calendar feed goes through the merge with the timetable (P3).
        lensCalendar.onEvents = { [weak self] events in self?.upcoming.setCalendarToday(events) }
        upcoming.onEvents = { [weak self] events in self?.lensController.setV2Events(events) }
        upcoming.onWake = { [weak self] in self?.conversation.scheduleContextUpdate() }
        upcoming.onBoundary = { [weak self] in self?.lensController.scheduleBoundary() }
        upcoming.store = vault.scheduleReader
        upcoming.notes = { [weak self] in self?.scheduleNotes() ?? [] }
        lensController.daySummaryProvider = { [weak self] at in self?.upcoming.daySummary(at: at) }
        lensController.onUpcomingWanted = { [weak self] wanted in
            guard let self else { return }
            if wanted { self.upcoming.start() } else { self.upcoming.stop() }
        }
        // Voice: the context line, the schedule tool and document recall.
        conversation.addOns.scheduleLine = { [weak self] at in self?.upcoming.contextLine(at: at) }
        tools.memoryScheduleInput = { [weak self] at in self?.upcoming.scheduleInput(at: at) }
        // Track cal (s1023): the calendar frame reads the asked days (Critique B4) and may ask for calendar access with
        // the app in front.
        tools.memoryScheduleInputFor = { [weak self] at, window in self?.upcoming.scheduleInput(at: at, covering: window) }
        conversation.addOns.requestCalendarAccess = { [weak self] in await self?.lensCalendar.requestAccessForAsk() ?? false }
        tools.memoryDocumentSearch = { [weak self] query, limit in
            guard let self, self.vault.importReady else { return [] }
            let vault = self.vault
            return MemoryDocumentSearch.hits(query, limit: limit, documents: vault.documents.filter { $0.status != .reading || !vault.documentText(docId: $0.id).isEmpty },
                                             text: { vault.documentText(docId: $0) })
        }
        // P1 -> P5.
        InboxDrain.shared.submit = { job in await MemoryImporter.shared.submit(job) }
        // Review fix: a shared job leaves the inbox only once every item's bytes are held (`durable`).
        InboxDrain.shared.submitDetailed = { job in await MemoryImporter.shared.submitDetailed(job) }
        // Every import-store change (import, edit, delete, pull, wipe): the lens list and the Memory page.
        vault.onImportChanged.append { [weak self] in self?.importStoreChanged() }
        // Landing fix (leave-now, 26 Oct, the final check): Forget everything sends the context again within its 1 s
        // debounce (the onWake pattern). Its Schedule: line named the wiped timetable, and the next send otherwise came only
        // after his next words, so the reply to his first question could still name a deleted class.
        vault.onWipe.append { [weak self] in self?.conversation.scheduleContextUpdate() }
        // Wipe fixes (26 Oct, item 1): Forget everything deletes the lens text log at once (every frame's words, 7 days).
        // Before, no hook reached it, and the old entries stayed readable and exportable until a relaunch.
        vault.onWipe.append { [weak self] in self?.lensController.forgetEverything() }
        // Wipe fixes (audit): a memory export left in tmp (the app was killed with its share sheet open) goes too.
        vault.onWipe.append { MemoryExportFiles.removeLeftovers() }
        wireMemoryImportPage()
    }

    /// Notes for the latest-note values (SPEC §5.6): the vault's automatic notes, masked.
    func scheduleNotes() -> [ScheduleNote] {
        vault.records.filter { $0.source == .autoLearned }
            .map { ScheduleNote(id: $0.id, text: $0.maskedText, createdAt: $0.createdAt, autoLearned: true) }
    }

    /// The import store changed: republish the merged list (lens) and the page's published values.
    func importStoreChanged() {
        upcoming.refresh()
        refreshMemoryImportPage()
        // Wipe fixes (the skeptic's should-fix): and the model's Schedule: line within the 1 s debounce (the onWake pattern),
        // so Forget everything's window, its Undo or an edit reach the reply to his next words.
        conversation.scheduleContextUpdate()
    }

    /// The vault unlocked or the auto-learner saved: relink each entry to its latest note (SPEC §5.6), then refresh.
    func relinkScheduleNotesNow() {
        guard vault.importReady else { return }
        vault.relinkScheduleNotes(Self.linkScheduleNotes)
        upcoming.refresh()
    }

    /// Conversation start (the glasses session's conversation): drain shared items and resume due reads.
    func patchM5ConversationStarted() {
        Task { await InboxDrain.shared.drain(reason: .session) }
        resumeMemoryImport()
    }

    // MARK: Memory page (P2)

    func refreshMemoryImportPage() {
        let page = MemoryImportPage.shared
        let docs = vault.documents.sorted { $0.createdAt > $1.createdAt }
        if page.documents != docs { page.documents = docs }
        let snapshot = vault.scheduleSnapshot
        if page.schedule != snapshot { page.schedule = snapshot }
        // Backup full: rows refused with 409 memory_full (the vault counts both stores).
        if page.backupRefused != vault.backupRefusedCount { page.backupRefused = vault.backupRefusedCount }
        if page.waitingInboxJobs != InboxDrain.shared.waiting { page.waitingInboxJobs = InboxDrain.shared.waiting }
        if page.droppedInboxJobs != InboxDrain.shared.droppedJobs { page.droppedInboxJobs = InboxDrain.shared.droppedJobs }
    }

    private func wireMemoryImportPage() {
        let page = MemoryImportPage.shared
        let importer = MemoryImporter.shared
        let vault = self.vault
        var a = MemoryImportActions()
        a.submit = { job in await importer.submit(job) }
        a.drainInbox = { await InboxDrain.shared.drain(reason: .manual) }
        a.clearDroppedInbox = { InboxDrain.shared.clearDropped() }
        a.thumb = { id in importer.thumb(documentId: id) }
        a.original = { id in importer.original(documentId: id) }
        a.text = { id in importer.text(documentId: id) }
        a.reread = { id in importer.rereadNow(documentId: id) }
        a.unlock = { id, password in await importer.unlockPDF(documentId: id, password: password) }
        a.importFeedNow = { id in importer.importFeedNow(documentId: id) }
        a.deleteDocument = { [weak self] id, alsoDerived in
            let ok = importer.deleteDocument(documentId: id, alsoDerived: alsoDerived)
            self?.importStoreChanged()
            return ok
        }
        a.saveSet = { [weak self] set in
            let ok = (try? vault.saveScheduleSet(ImportWeekMapping.cappedIfOpen(set))) != nil
            self?.importStoreChanged()
            return ok
        }
        a.saveEntries = { [weak self] setId, entries in
            let ok = (try? vault.saveScheduleEntries(setId: setId, entries)) != nil
            self?.importStoreChanged()
            return ok
        }
        a.deleteEntry = { [weak self] setId, entryId in
            let ok = (try? vault.deleteScheduleEntry(setId: setId, entryId: entryId)) != nil
            self?.importStoreChanged()
            return ok
        }
        a.deleteSet = { [weak self] setId in
            let ok = (try? vault.deleteScheduleSet(id: setId)) != nil
            self?.importStoreChanged()
            return ok
        }
        a.restoreSet = { [weak self] setId in
            guard let self else { return false }
            let ok = self.restoreScheduleSet(setId)
            self.importStoreChanged()
            return ok
        }
        a.rereadSet = { id in importer.rereadSet(setId: id) }
        a.week = { snapshot, setId, monday in ImportWeekMapping.week(snapshot: snapshot, setId: setId, monday: monday) }
        a.exportEvents = { snapshot, start in
            ImportWeekMapping.exportEvents(snapshot: snapshot, start: start, weeks: MemoryImportCopy.exportWeeks)
        }
        page.actions = a
        // Published values follow the stores (the page also refreshes on every import-store change).
        extraM5Observers.append(vault.$documents.sink { [weak self] _ in
            Task { @MainActor in self?.refreshMemoryImportPage() }
        })
        extraM5Observers.append(vault.$scheduleSnapshot.sink { [weak self] _ in
            Task { @MainActor in self?.refreshMemoryImportPage() }
        })
        extraM5Observers.append(vault.$backupRefusedCount.sink { [weak self] _ in
            Task { @MainActor in self?.refreshMemoryImportPage() }
        })
        extraM5Observers.append(InboxDrain.shared.$waiting.sink { [weak self] _ in
            Task { @MainActor in self?.refreshMemoryImportPage() }
        })
        extraM5Observers.append(InboxDrain.shared.$droppedJobs.sink { [weak self] _ in
            Task { @MainActor in self?.refreshMemoryImportPage() }
        })
    }
}
