// Patch A2 "remembers everything" (founder, 1 Oct night; PATCH_A2_PLAN.md §2 M1-M3, §5 X1 steps 3-4). Owner: X1.
// The automatic memory loop: archive every addressed wearer line and Aster line (encrypted, on this
// phone), cut a batch at conversation end / standby / a pause of 60 s / every 10 addressed turns / a call
// rotation, send it MASKED to the extractor, keep only items that pass the M3 guards, and save them in
// the vault as `.autoLearned` with NO confirmation: nothing is shown on the lens, nothing is spoken.
//
// - Never on the turn path: batches run in their own task, one at a time, after the turn's events.
// - Extractor: aster-api's route by default (D-X1-1); Apple's on-device model when the dev flag is on,
//   or as the fallback when the route is missing (404) or failed twice in a row.
// - A failed batch keeps its checkpoint and backs off (1 min, 5 min, 30 min, 6 h); after 14 days it is
//   given up. At most 40 automatic notes per local day; the rest wait for the next day's batches.
// - A newer value (`replaces_text` matched a note) replaces that note silently; a conflicting note
//   without it is kept beside the old one. Duplicates and tombstoned (forgotten) texts are skipped.
// Logs carry counts, codes and ms only. Nothing here is hardware-verified.

import Foundation

@MainActor
final class MemoryAutoLearner {
    let archive: MemoryTranscriptArchive
    let vault: MemoryVault
    var server: MemoryExtracting?
    /// Apple's on-device model (`MemoryOnDeviceExtractor`), nil when unavailable on this phone.
    var onDevice: MemoryExtracting?
    /// `ExperienceSettings.memoryAutoActive` (Personal use + Remember conversations + Memory on).
    var enabled = true
    /// `flagMemoryExtractOnDevice`: try the on-device model first.
    var preferOnDevice = false
    /// The Undo window a silent replace keeps the old note for (settings).
    var undoSeconds: Double = 8
    var calendar: Calendar = .current
    var now: () -> Date = { Date() }
    var log: (String, [String: JSONValue]) -> Void = { _, _ in }
    /// Called after notes were learned (the conversation refreshes its lens projection and context).
    var onLearned: ((Int) -> Void)?
    /// s1025 r3 (re-check 3, should-fix): run after a request reached back into the conversation that just ended and
    /// marked its latest turn private (`privateLine`). RECENT CONVERSATION's live item carries that conversation in its
    /// 24 h block, so the controller rebuilds it (`recentContextWatch`).
    var onEarlierTurnPrivate: [() -> Void] = []

    private(set) var running = false
    private var queued: [(UUID, MemoryExtraction.Trigger)] = []
    /// Consecutive server failures (missing route counts as permanent for this run).
    private var serverFailures = 0
    private var serverMissing = false
    private var current: UUID?

    init(archive: MemoryTranscriptArchive, vault: MemoryVault) {
        self.archive = archive
        self.vault = vault
        vault.onForget.append { [weak self] record in self?.noteForgotten(record) }
        vault.onUndoForget.append { [weak self] record in
            let print = MemoryExtraction.fingerprint(record.text)
            self?.archive.removeTombstone(print)
            self?.archive.restoreLines(fingerprint: print)
        }
        vault.onKeyChanged.append { [weak self] in self?.archive.rekey() }
        vault.onWipe.append { [weak self] in
            self?.queued.removeAll()
            self?.archive.wipe()
            self?.archive.unlock()
        }
    }

    var isActive: Bool { enabled && archive.state == .ready }
    /// Conversations forgotten one by one or taken off the record in this run: a batch save that lands
    /// after the forget is deleted again (Clear all keeps notes, so it is not here).
    private var explicitlyForgotten = Set<UUID>()
    /// Per conversation: the next wearer line until this time is private ("remember something privately" …).
    private var privateCarryUntil: [UUID: Date] = [:]
    /// s1025 r3 fix-up: how many wearer lines the carry still marks ("Keep the next two questions private.").
    private var privateCarryLeft: [UUID: Int] = [:]
    /// s1025 r3 fix-up: conversations whose every later wearer line is private ("Keep this conversation private.").
    private var privateRest = Set<UUID>()

    /// A forgotten note: tombstone its exact text, mark the archive lines that ground it (recall and
    /// extraction skip them), keep its hashed words (a reworded copy is never re-learned), and drop the day
    /// summaries of those lines.
    private func noteForgotten(_ record: MemoryRecord) {
        let print = MemoryExtraction.fingerprint(record.text)
        archive.addTombstone(print)
        let days = archive.forgetLines(fingerprint: print, text: record.text, conversation: nil, calendar: calendar)
        archive.dropDaySummaries(days)
        log("memory_forget_lines", ["days": .int(days.count)])
    }

    // MARK: Archiving (HistoryStore.onLine)

    /// One History line. Only addressed wearer lines (`addressed == true`) and Aster lines are archived (D-X1-2).
    func lineAppended(conversation id: UUID, startedAt: Date, line: MemoryTranscriptLine, addressed: Bool?) {
        guard isActive else { return }
        switch line.speaker {
        case .you:
            guard addressed == true else { return }
            var line = line
            if privateLine(id, line) { line.isPrivate = true }
            archive.append(id, line: line, startedAt: startedAt)
            if MemoryExtraction.shouldRun(.turns, pendingUserLines: archive.transcript(id)?.pendingUserLines ?? 0) {
                trigger(id, .turns)
            }
        case .aster:
            archive.append(id, line: line, startedAt: startedAt)
        }
    }

    /// s1023 history: one lookup line (`MemoryTranscriptLine.aside`: an ask, or its result put right behind the ask
    /// with `after`) for recall and the next sessions' RECENT CONVERSATION. Never extracted (`MemoryExtraction.batch`
    /// withholds it); refused for an off-the-record conversation by the archive. Returns whether it was archived.
    @discardableResult
    func asideAppended(conversation id: UUID, startedAt: Date, line: MemoryTranscriptLine, after: UUID?) -> Bool {
        guard isActive, line.aside != nil else { return false }
        archive.append(id, line: line, startedAt: startedAt, after: after)
        return archive.transcript(id)?.lines.contains { $0.id == line.id } ?? false
    }

    /// "Remember privately that …" (`MemorySaveIntent.asksPrivate`), or the line right after "remember
    /// something privately" / "keep the next thing private" within the carry window: kept off the extractor.
    /// s1025 r2 re-check 2: "Keep that private." points back: the turn before it is marked private in the archive
    /// (`MemoryTranscriptArchive.markLatestTurnPrivate`, called before this line is appended), and nothing is carried.
    /// s1025 r3 (re-check 3, should-fix): with nothing in this conversation to point back at (the request opens it, or
    /// follows only the bare name or a command), the conversation whose last line came at most
    /// `MemorySaveIntent.reachBackSeconds` before it is the one meant (`conversationJustBefore`): its latest turn is
    /// marked and RECENT CONVERSATION's live item is rebuilt (`onEarlierTurnPrivate`). Either way the automatic notes
    /// learned from the marked turn go (`deleteNotesLearned`): a private turn is never extracted, and the batch of a
    /// conversation that ended usually ran at its end.
    /// s1025 r3 fix-up (skeptic, must-fix): "nothing to point back at" is no turn of its own (`hasTurn`): a camera look is
    /// one, so a look that opens the conversation is marked and nothing is reached back into (9de728d marked the
    /// conversation before and deleted its note). With none, what this conversation holds (the bare name, commands, a
    /// follow-up such as "Tell me more." and its reply) is marked too.
    /// s1025 r3 fix-up (skeptic, should-fix): a counted request marks that many turns of their own ("Keep the last two
    /// searches private."), and "Keep this conversation private." every line of it, and every later wearer line of it
    /// (`privateRest`).
    /// s1025 r3 privacy unit (P2): when a batch already read the marked turn, that day's summary goes too, as a forget's
    /// does (`extractedDays`); logged with counts only (`memory_private_turn` lines, notes, days).
    private func privateLine(_ id: UUID, _ line: MemoryTranscriptLine) -> Bool {
        var isPrivate = MemorySaveIntent.asksPrivate(line.text) || privateRest.contains(id)
        if let until = privateCarryUntil[id] {
            privateCarryUntil[id] = nil
            let left = privateCarryLeft.removeValue(forKey: id) ?? 1
            if line.at <= until {
                isPrivate = true
                if left > 1 {
                    privateCarryUntil[id] = line.at.addingTimeInterval(MemorySaveIntent.carryWindowSeconds)
                    privateCarryLeft[id] = left - 1
                }
            }
        }
        let scope = MemorySaveIntent.privateScope(line.text)
        if MemorySaveIntent.asksPrivateForPrevious(line.text) {
            let turns = scope?.turns ?? 1
            // s1025 r3 privacy unit (P2): read before the mark, the days whose summary a batch may have written from it.
            let hereDays = extractedDays(id, turns: turns)
            let here = archive.markLatestTurnPrivate(id, turns: turns)
            var removed = here > 0 ? deleteNotesLearned(fromLatestTurnOf: id, turns: turns) : 0
            var days = here > 0 ? hereDays : []
            var earlier: UUID?
            var earlierMarked = 0
            if !hasTurn(id), let before = conversationJustBefore(id, at: line.at) {
                earlier = before
                let earlierDays = extractedDays(before, turns: turns)
                earlierMarked = archive.markLatestTurnPrivate(before, turns: turns)
                if earlierMarked > 0 {
                    removed += deleteNotesLearned(fromLatestTurnOf: before, turns: turns)
                    days.formUnion(earlierDays)
                }
            }
            archive.dropDaySummaries(days)
            log("memory_private_turn", ["lines": .int(here + earlierMarked), "earlier": .bool(earlier != nil),
                                        "notes": .int(removed), "turns": .int(min(turns, 9)), "days": .int(days.count)])
            if earlierMarked > 0 { onEarlierTurnPrivate.forEach { $0() } }
        }
        if scope?.rest == true { privateRest.insert(id) }
        // The private request carries no fact of its own ("remember something privately", "keep the next
        // thing private"): the fact is the next wearer line.
        if MemorySaveIntent.carriesPrivateToNext(line.text) {
            privateCarryUntil[id] = line.at.addingTimeInterval(MemorySaveIntent.carryWindowSeconds)
            if let scope, scope.direction == .forward, scope.turns > 1 { privateCarryLeft[id] = scope.turns }
        }
        return isPrivate
    }

    /// s1025 r3: this conversation holds a wearer turn of its own to point back at (never the bare name or a command).
    /// s1025 r3 fix-up: `MemorySaveIntent.opensOwnTurn` (a camera look is one; a follow-up is not).
    private func hasTurn(_ id: UUID) -> Bool {
        archive.transcript(id)?.lines.contains {
            $0.speaker == .you && $0.aside == nil && MemorySaveIntent.opensOwnTurn($0.text)
        } ?? false
    }

    /// s1025 r3: the newest other conversation whose last line came at most `MemorySaveIntent.reachBackSeconds` before
    /// `at` (an off-the-record or forgotten one is no longer in the archive).
    private func conversationJustBefore(_ id: UUID, at: Date) -> UUID? {
        archive.transcripts.compactMap { t -> (UUID, Date)? in
            guard t.id != id, let last = t.lines.last?.at else { return nil }
            let gap = at.timeIntervalSince(last)
            return gap >= 0 && gap <= MemorySaveIntent.reachBackSeconds ? (t.id, last) : nil
        }.max { $0.1 < $1.1 }?.0
    }

    /// s1025 r3: the automatic notes learned from the conversation's latest turn (its wearer lines ground them, by the
    /// extractor's own test, `MemoryExtraction.groundingShare`) are deleted at once, like Delete now. Returns how many.
    /// s1025 r3 fix-up: the turns the archive marked (`MemoryTranscriptArchive.meantTurnStart`).
    @discardableResult
    private func deleteNotesLearned(fromLatestTurnOf id: UUID, turns: Int = 1) -> Int {
        guard vault.state == .ready, let t = archive.transcript(id),
              let start = MemoryTranscriptArchive.meantTurnStart(t.lines, turns: turns)
        else { return 0 }
        let sources = t.lines[start...].filter { $0.speaker == .you && $0.aside == nil }.map(\.text)
        let learned = vault.allRecords { record in
            record.source == .autoLearned && record.sourceConversation == id
                && MemoryGrounding.check(fact: record.text, sources: sources, share: MemoryExtraction.groundingShare).grounded
        }
        for record in learned {
            Task { @MainActor [vault] in try? await vault.deleteExpired(id: record.id) }
        }
        return learned.count
    }

    /// s1025 r3 privacy unit (P2): the local days of the turns a request that points back is about to mark, when a batch
    /// already read a line it marks (below `extractedThrough`). That batch's day summary may say what the turn was about,
    /// and the batch filed it under its last line's day, one of these. Empty when no batch read it: a later batch withholds
    /// the private lines, so its summary never holds them. Read before the mark.
    private func extractedDays(_ id: UUID, turns: Int) -> Set<String> {
        guard let t = archive.transcript(id), let start = MemoryTranscriptArchive.meantTurnStart(t.lines, turns: turns)
        else { return [] }
        let read = max(start, min(t.extractedThrough, t.lines.count))
        guard t.lines[start..<read].contains(where: { $0.isPrivate != true }) else { return [] }
        return Set(t.lines[start...].map { MemoryExtraction.dayKey($0.at, calendar: calendar) })
    }

    /// The conversation ended (History `end`): flush and extract what is left.
    func conversationEnded(_ id: UUID) {
        guard isActive else { return }
        archive.end(id, at: now())
        trigger(id, .conversationEnd)
    }

    /// Off the record: delete what this conversation holds and stop archiving it, including the automatic
    /// notes an earlier batch learned from it and the summary of the day(s) it ran on.
    func offRecord(_ id: UUID) {
        guard archive.state == .ready else {
            // Memory off / locked: replayed right after the next unlock (`replayPending`).
            archive.queue(forget: nil, offRecord: id)
            log("memory_forget_queued", ["off_record": true])
            return
        }
        explicitlyForgotten.insert(id)
        queued.removeAll { $0.0 == id }
        let days = summaryDays([id])
        archive.setOffRecord(id)
        archive.dropDaySummaries(days)
        let removed = deleteLearnedNotes(from: [id])
        log("memory_off_record", ["notes": .int(removed), "days": .int(days.count)])
    }

    /// The local days a conversation's lines fall on (its day summary may hold what it was about).
    private func summaryDays(_ ids: Set<UUID>) -> Set<String> {
        var days = Set<String>()
        for id in ids {
            guard let t = archive.transcript(id) else { continue }
            days.insert(MemoryExtraction.dayKey(t.startedAt, calendar: calendar))
            for line in t.lines { days.insert(MemoryExtraction.dayKey(line.at, calendar: calendar)) }
        }
        return days
    }

    /// Deletes at once the automatic notes learned from `ids` (like Delete now). Returns how many.
    @discardableResult
    private func deleteLearnedNotes(from ids: Set<UUID>) -> Int {
        guard vault.state == .ready else { return 0 }
        // Every decrypted record: expired ones (grace period, Memory › Expired) and those hidden by an Undo
        // window too, so neither Keep nor Undo can bring a forgotten conversation's note back.
        let learned = vault.allRecords { record in
            guard record.source == .autoLearned, let source = record.sourceConversation else { return false }
            return ids.contains(source)
        }
        for record in learned {
            Task { @MainActor [vault] in try? await vault.deleteExpired(id: record.id) }
        }
        return learned.count
    }

    /// Right after the archive unlocks (before `retryPending`): History deletes and off-the-record requests
    /// made while it was closed.
    func replayPending() {
        guard archive.state == .ready else { return }
        let p = archive.takePending()
        guard !p.isEmpty else { return }
        if p.clearAll { forgetConversations(nil) }
        if !p.forget.isEmpty { forgetConversations(Set(p.forget)) }
        for id in p.offRecord { offRecord(id) }
        log("memory_forget_replayed", ["count": .int(p.forget.count), "off_record": .int(p.offRecord.count),
                                       "all": .bool(p.clearAll)])
    }

    /// "Forget this conversation" (D-X1-4): its transcript and the automatic notes whose only source it
    /// was (deleted at once, like Delete now). nil = Clear all History: every transcript and every day
    /// summary goes; notes stay. While the archive is closed the request is queued (`replayPending`).
    func forgetConversations(_ ids: Set<UUID>?) {
        guard archive.state == .ready else {
            // Memory off / locked: History already deleted its record; the archive follows at the next unlock.
            archive.queue(forget: ids)
            log("memory_forget_queued", ["count": .int(ids?.count ?? 0), "all": .bool(ids == nil)])
            return
        }
        guard let ids else {
            queued.removeAll()
            archive.delete(nil)
            // The day summaries say what the conversations were about: they go too (notes stay).
            archive.dropAllDaySummaries()
            log("memory_forget_conversation", ["all": true])
            return
        }
        explicitlyForgotten.formUnion(ids)
        queued.removeAll { ids.contains($0.0) }
        // The day summary may say what a forgotten conversation was about: the whole day's summary goes.
        let days = summaryDays(ids)
        archive.delete(ids)
        archive.dropDaySummaries(days)
        let removed = deleteLearnedNotes(from: ids)
        log("memory_forget_conversation", ["count": .int(ids.count), "notes": .int(removed), "days": .int(days.count)])
    }

    // MARK: Triggers

    func trigger(_ id: UUID, _ reason: MemoryExtraction.Trigger) {
        guard isActive, let transcript = archive.transcript(id) else { return }
        guard MemoryExtraction.shouldRun(reason, pendingUserLines: transcript.pendingUserLines) else { return }
        // A failed batch waits out its backoff (the end of the conversation may try once more).
        if reason != .conversationEnd, let next = transcript.nextAttemptAt, next > now() { return }
        if !queued.contains(where: { $0.0 == id }) { queued.append((id, reason)) }
        drain()
    }

    /// Unlock / app start: every transcript with lines left whose backoff has passed.
    func retryPending() {
        guard isActive else { return }
        let t = now()
        for transcript in archive.pending(now: t) {
            if MemoryExtraction.expired(transcript, now: t) {
                archive.giveUp(transcript.id)
                log("memory_extract_given_up", ["lines": .int(transcript.pendingUserLines)])
                continue
            }
            if !queued.contains(where: { $0.0 == transcript.id }) { queued.append((transcript.id, .retry)) }
        }
        drain()
    }

    private func drain() {
        guard !running, !queued.isEmpty else { return }
        running = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            while !self.queued.isEmpty {
                let (id, reason) = self.queued.removeFirst()
                await self.runBatches(id, reason: reason)
            }
            self.running = false
        }
    }

    /// Runs batches for one conversation until nothing is left, a batch fails, or the daily cap is hit.
    func runBatches(_ id: UUID, reason: MemoryExtraction.Trigger) async {
        var guardCount = 0
        while guardCount < 10, isActive, let t = archive.transcript(id), t.pendingUserLines > 0 {
            guardCount += 1
            guard await runOnce(t, reason: reason) else { return }
        }
    }

    /// One batch. True when it succeeded (the checkpoint moved), or when its answer was set aside because a line it sent
    /// is withheld now (`withheldSince`): the checkpoint stays and `runBatches` cuts the next batch at once.
    @discardableResult
    func runOnce(_ transcript: MemoryTranscript, reason: MemoryExtraction.Trigger) async -> Bool {
        // Notes are learned only once the vault is the source of truth (migration done); lines are archived
        // before that and extracted afterwards.
        guard vault.state == .ready, !vault.isReadOnlyPhone, !vault.forgetEverythingPending, case .done = vault.migration else {
            return false
        }
        let today = MemoryExtraction.learnedToday(vault.records, now: now(), calendar: calendar)
        guard today < MemoryExtraction.autoItemsPerDay else {
            log("memory_extract_capped", ["today": .int(today)])
            return false
        }
        guard let batch = MemoryExtraction.batch(transcript, notes: vault.records, timeZone: calendar.timeZone) else {
            archive.setCheckpoint(transcript.id, through: transcript.lines.count)
            return true
        }
        let started = Date()
        let extractor: (MemoryExtracting, String)?
        if preferOnDevice, let onDevice { extractor = (onDevice, "device") }
        else if !serverMissing, serverFailures < MemoryExtraction.maxFailuresBeforeOnDevice, let server { extractor = (server, "server") }
        else if let onDevice { extractor = (onDevice, "device") }
        else if let server { extractor = (server, "server") }
        else { extractor = nil }
        guard let (engine, via) = extractor else { return false }
        current = transcript.id
        defer { current = nil }
        let result: MemoryExtractResult
        do {
            result = try await engine.extract(batch.request)
            if via == "server" { serverFailures = 0 }
        } catch {
            let code = (error as? MemoryExtractFailure)?.code ?? "failed"
            if via == "server" {
                serverFailures += 1
                if code == "not_found" { serverMissing = true }
            }
            archive.noteFailure(transcript.id, now: now())
            log("memory_extract", ["ok": false, "via": .string(via), "code": .string(code), "trigger": .string(reason.rawValue),
                                   "lines": .int(batch.request.lines.count),
                                   "ms": .int(Int(Date().timeIntervalSince(started) * 1000))])
            return false
        }
        // The conversation may have been forgotten (or gone off the record) while the batch ran.
        guard archive.transcript(transcript.id) != nil, vault.state == .ready else { return false }
        // Quality 25 Oct r3 follow-up (the privacy check's should-fix 2): a line the batch sent was made private ("Keep
        // that private.") or forgotten while it was with the extractor. Its answer is set aside: no note it learned is
        // saved and its day summary is not merged. The checkpoint stays, so the next batch withholds those lines.
        let withheld = withheldSince(batch)
        if withheld.count > 0 {
            log("memory_extract_discarded", ["why": .string(withheld.madePrivate ? "private" : "forgotten"),
                                             "withheld": .int(withheld.count), "via": .string(via),
                                             "trigger": .string(reason.rawValue), "lines": .int(batch.request.lines.count),
                                             "ms": .int(Int(Date().timeIntervalSince(started) * 1000))])
            return true
        }
        let (accepted, rejected) = MemoryExtraction.accept(result, batch: batch, existing: vault.records,
                                                           tombstones: archive.tombstones,
                                                           forgottenShapes: archive.forgottenShapes, calendar: calendar)
        var saved = 0, replaced = 0
        let room = max(0, MemoryExtraction.autoItemsPerDay - today)
        var unsaved: ArraySlice<MemoryExtraction.Accepted> = accepted.dropFirst(room)
        for (index, item) in accepted.prefix(room).enumerated() {
            // Forgotten or off the record while an earlier save of this batch awaited: save nothing more.
            guard archive.transcript(transcript.id) != nil else { break }
            let outcome = await save(item, conversation: transcript.id)
            if case .stop = outcome {
                unsaved = accepted[index...]
                break
            }
            if case .saved = outcome { saved += 1 }
            if case .replaced = outcome { replaced += 1 }
        }
        // Items past the daily cap (or a full memory) wait: the checkpoint stops at their first line, and a
        // later batch re-reads from there (what was saved meanwhile is skipped as a duplicate).
        guard archive.transcript(transcript.id) != nil else {
            // A save that was already in flight when the conversation was forgotten (or taken off the record)
            // may have landed. Clear all keeps notes, so only an explicit forget deletes it again.
            if explicitlyForgotten.contains(transcript.id) { deleteLearnedNotes(from: [transcript.id]) }
            return false
        }
        let resumeAt = unsaved.flatMap(\.lineIndexes).min()
        archive.setCheckpoint(transcript.id, through: min(batch.through, resumeAt ?? batch.through))
        archive.mergeDaySummary(day: MemoryExtraction.dayKey(transcript.lines.last?.at ?? now(), calendar: calendar),
                                text: result.daySummary, at: now())
        var data: [String: JSONValue] = ["ok": true, "via": .string(via), "trigger": .string(reason.rawValue),
                                         "lines": .int(batch.request.lines.count), "items": .int(result.items.count),
                                         "saved": .int(saved), "replaced": .int(replaced),
                                         "ms": .int(Int(Date().timeIntervalSince(started) * 1000))]
        for (why, n) in rejected { data["dropped_" + why.rawValue] = .int(n) }
        log("memory_extract", data)
        if saved + replaced > 0 { onLearned?(saved + replaced) }
        return true
    }

    /// Quality 25 Oct r3 follow-up: how many lines `batch` sent its transcript withholds now (`MemoryExtraction.batch`'s
    /// rule: made private or forgotten since the batch was cut), and whether one was made private. Read after the
    /// extractor answers: "Keep that private." or a forget can land while the batch is with it.
    private func withheldSince(_ batch: MemoryExtractionBatch) -> (count: Int, madePrivate: Bool) {
        guard let t = archive.transcript(batch.conversationId) else { return (0, false) }
        let sent = Set(batch.lines.values.map(\.id))
        let now = t.lines.filter { sent.contains($0.id) }
        let madePrivate = now.filter { $0.isPrivate == true }.count
        let forgotten = now.filter { $0.isPrivate != true && $0.isForgotten }.count
        return (madePrivate + forgotten, madePrivate > 0)
    }

    enum SaveResult { case saved, replaced, skipped, stop }

    /// Saves one accepted item silently. A newer value replaces its note; a conflict without one is
    /// kept beside the old note; a duplicate is skipped.
    func save(_ item: MemoryExtraction.Accepted, conversation: UUID) async -> SaveResult {
        var request = MemorySaveRequest(text: item.text, kindHint: item.kind, expiresPhrase: item.expiresPhrase,
                                        replacesAlias: item.replaces.map { vault.alias(for: $0) }, source: .autoLearned,
                                        surface: .phone)
        request.sourceConversation = conversation
        request.signalsChange = item.replaces != nil
        request.askedPrivate = item.sealWhole
        switch await vault.save(request) {
        case .saved(_, let old):
            if old != nil { scheduleCommit() }
            return old == nil ? .saved : .replaced
        case .needsUpdateConfirmation(let proposed, let conflict):
            if item.replaces == conflict.existingId {
                if case .saved = await vault.confirmUpdate(proposed: proposed, replacing: conflict.existingId) {
                    scheduleCommit()
                    return .replaced
                }
                return .skipped
            }
            if case .saved = await vault.commitAsNew(proposed) { return .saved }
            return .skipped
        case .duplicate:
            return .skipped
        case .refused(let error):
            return error == .full || error == .memoryLocked ? .stop : .skipped
        }
    }

    /// A replaced note is hidden at once and deleted after the Undo window, like a forget (§5.4).
    private func scheduleCommit() {
        let window = undoSeconds
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((window + 0.5) * 1_000_000_000))
            await self?.vault.commitPendingForgets(undoWindow: window)
        }
    }

    // MARK: Context and recall (M4)

    /// The MEMORY item sent at connect in auto mode (≤ 1,200 characters, masked).
    func contextItem() -> String? {
        guard vault.state == .ready else { return nil }
        return MemoryAutoContext.item(records: vault.records, persons: vault.persons, summaries: archive.meta.summaries,
                                      now: now(), calendar: calendar)
    }

    /// s1023 history (RC4): only while conversations are remembered (`isActive`: Remember conversations on and the
    /// archive open); with it off, recall never searches past conversations.
    func searchConversations(_ query: MemoryTranscriptQuery) -> [MemoryTranscriptHit] {
        guard isActive else { return [] }
        return archive.search(query)
    }
}
