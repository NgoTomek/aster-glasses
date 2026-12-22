// Memory v2 phone presentation (docs/memory/MEMORY_SPEC.md §7.1-§7.4, §10.2, §12; BUILD_PLAN §6 M4).
// Owner: M4. PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// Everything the Memory tab, the item detail, the migration screen and Forget everything say is
// generated here from the vault's records, so the copy can be tested without a phone:
// - Sealed spans (codes, PINs, account numbers) show as "••••" on the phone list until tapped (§2.4).
// - Expired items stay 24 h with Keep / Delete now (§10.2); the line says how long is left.
// - Migrated notes with no known date say "Saved before <date>", never an invented date (§2.2).
// - D7 (founder 1 Oct): History is NOT scrubbed when a note is forgotten. No line here claims it
//   is; the honest limits say the opposite.
// - D1 (founder 1 Oct): the encrypted iCloud Keychain backup is preselected on migration. Apple's
//   rules for synchronised Keychain items are unchecked [M], so the copy does not promise that a
//   new iPhone restores; it says that has not been tested.
// Nothing here is hardware-verified. Note text is never logged.

import Foundation

// MARK: - Storage copy (§7.1 header, §12 step 10, §11.1 "Copy")

/// §5.6 "Off the record" on Home (review fix: one-way for the conversation, with the honest
/// limit that the live audio still goes to OpenAI while the conversation runs).
enum OffRecordCopy {
    static let button = "Go off the record"
    static let confirm = "This conversation won't be kept in History. What it holds so far is deleted now. "
        + "Nothing is saved to memory. Audio still goes to OpenAI while you talk."
    static let onTitle = "Off the record for this conversation"
    static let onDetail = "History won't keep it and nothing is saved. Audio still goes to OpenAI while you talk."
}

enum MemoryPhoneCopy {
    /// `PrivacyFacts.memoryLocation` for the live memory path and backup mode.
    static func location(path: MemoryPath, backup: MemoryBackupMode) -> String {
        guard path == .vault else { return AsterPrivacyConfig.memoryLocation }
        return backupIsOn(backup) ? onPhoneWithBackup : onPhone
    }

    static let onPhone = "On this phone, encrypted"
    static let onPhoneWithBackup = "On this phone, encrypted \u{00B7} encrypted backup"

    /// The Memory tab's header line (§7.1 "On this phone · encrypted backup").
    static func headerLine(backup: MemoryBackupMode) -> String {
        backupIsOn(backup) ? "On this phone \u{00B7} encrypted backup" : "On this phone \u{00B7} no backup"
    }

    static func backupIsOn(_ mode: MemoryBackupMode) -> Bool { mode == .iCloudKeychain || mode == .recoveryKey }

    /// Home's Memory row suffix (review fix): the encrypted copy on Aster's server is named.
    static func homeLocation(backedUp: Bool) -> String {
        backedUp ? "On this phone \u{00B7} encrypted backup" : "On this phone"
    }

    /// S0 (§10.4): the exact legacy "deleted" sentence. True only once the founder has deployed S0.
    static let legacyDeleted = "Deleted from Aster\u{2019}s server within a minute"
    static let legacyDeletedClause = "deleted from Aster\u{2019}s server within a minute"

    /// "143 things Aster remembers" (§7.1).
    static func countLine(_ n: Int) -> String {
        switch n {
        case 0: return "Nothing saved yet"
        case 1: return "1 thing Aster remembers"
        default: return "\(grouped(n)) things Aster remembers"
        }
    }

    /// The quiet notice at 1,900 and the full line at 2,000 (§2.3). nil below the notice.
    static func capacityNotice(_ n: Int) -> String? {
        if n >= MemoryLimits.items { return "Memory is full (\(grouped(MemoryLimits.items))). Forget something to save more." }
        if n >= MemoryLimits.itemsNotice { return "Memory is nearly full: \(grouped(n)) of \(grouped(MemoryLimits.items))." }
        return nil
    }

    /// P10: what Aster cannot do, said plainly (§1, §2.4 honest limit, §13 F4/F10, D7, D13).
    static func limits(openAIRetention: String, backup: MemoryBackupMode) -> [String] {
        var lines = [
            "When you save something, what you said in that turn reaches OpenAI, codes included. Hiding a code protects later turns, not that one.",
            "Aster can\u{2019}t tell who is speaking. If someone near you says \u{201C}remember\u{2026}\u{201D}, you see the card and can undo it.",
            "Forgetting a note doesn\u{2019}t change History. A conversation keeps its words until History deletes it.",
            "Facts you save about other people come only from your words. They haven\u{2019}t agreed to it.",
            openAIRetention,
        ]
        if !backupIsOn(backup) {
            lines.append("Your memory is only on this phone. If you lose it, your memory is gone.")
        }
        return lines
    }

    // MARK: Backup (§3.3, §7.2, D1)

    static func backupTitle(_ mode: MemoryBackupMode) -> String {
        switch mode {
        case .iCloudKeychain: return "Back up, encrypted (iCloud Keychain)"
        case .recoveryKey: return "Use a recovery key"
        case .phoneOnly: return "Keep on this phone only"
        case .undecided: return "Not chosen yet"
        }
    }

    static func backupDetail(_ mode: MemoryBackupMode) -> String {
        switch mode {
        case .iCloudKeychain:
            return "The key is saved in your iCloud Keychain. Aster\u{2019}s server keeps only encrypted copies it can\u{2019}t read. Restoring on a new iPhone hasn\u{2019}t been tested yet."
        case .recoveryKey:
            return "You get a 26-character key, shown once. Keep it somewhere safe: without it the backup can\u{2019}t be read. Aster\u{2019}s server keeps only encrypted copies."
        case .phoneOnly:
            return "Only on this phone. If you lose it, your memory is gone."
        case .undecided:
            return "Choose how your memory is kept."
        }
    }

    /// The choices in the order the migration screen and Settings show them (D1 first).
    static let backupChoices: [MemoryBackupMode] = [.iCloudKeychain, .recoveryKey, .phoneOnly]

    static func backupStatus(_ status: MemoryBackupStatus, now: Date, calendar: Calendar = .current) -> String {
        guard backupIsOn(status.mode) else { return status.mode == .phoneOnly ? "Off" : "Not chosen" }
        if status.serverMissing { return "Waiting for Aster\u{2019}s server" }
        if status.pendingPushes > 0 { return "\(status.pendingPushes) waiting to back up" }
        guard let last = status.lastSync else { return "On" }
        return "On \u{00B7} \(MemoryPresentation.shortDay(last, now: now, calendar: calendar))"
    }

    static let serverMissing = "Aster\u{2019}s server can\u{2019}t keep a backup yet. Your memory is safe on this phone; the backup starts when the server is updated."

    /// 26 characters shown in groups of 4 or 5 for reading aloud or copying ("ABCD EFGH …").
    static func groupedRecoveryKey(_ key: String) -> String {
        let chars = Array(key.filter { !$0.isWhitespace })
        return stride(from: 0, to: chars.count, by: 4).map { String(chars[$0..<min($0 + 4, chars.count)]) }.joined(separator: " ")
    }

    static let recoveryKeyOnce = "This key is shown once. Save it in Files or a password manager now. Aster can\u{2019}t show it again."

    // MARK: Migration (§7.2, §12)

    static func migrationHeadline(count: Int) -> String {
        if count == 0 { return "Memory is moving to this phone, encrypted. Aster\u{2019}s server will no longer keep your notes." }
        let notes = count == 1 ? "Your note is" : "Your \(count) notes are"
        return "\(notes) moving to this phone, encrypted. Aster\u{2019}s server will no longer be able to read them."
    }

    static func migrationClips(_ n: Int) -> String? {
        guard n > 0 else { return nil }
        return n == 1 ? "1 saved AI answer stays on Aster\u{2019}s server, under Saved answers."
                      : "\(n) saved AI answers stay on Aster\u{2019}s server, under Saved answers."
    }

    static let migrationNothingDeleted = "Nothing is deleted from Aster\u{2019}s server until every note is safely on this phone."
    static let migrationMove = "Move notes"
    static let migrationBanner = "Move your notes to this phone"
    static let migrationBannerDetail = "Encrypted, so Aster\u{2019}s server can\u{2019}t read them."
    static let migrationNeedsPairing = "Pair again to bring your notes to this phone. Nothing is deleted."

    static func migrationFailed(_ code: String) -> String {
        switch code {
        case "notes_changed": return "Your notes changed while moving. Nothing was deleted. Try again."
        case "memory_backup_off": return "Aster\u{2019}s server can\u{2019}t keep a backup yet. Nothing was deleted. Choose \u{201C}Keep on this phone only\u{201D} or try later."
        default: return "Moving your notes didn\u{2019}t finish. Nothing was deleted. Try again."
        }
    }

    static let migrationDone = "Your notes are on this phone now."
    static let sortTitle = "Sort your notes"
    static let sortDetail = "Optional. Choose each note\u{2019}s kind, and mark private notes so they go on the lens, not out loud. Nothing changes without a tap."

    // MARK: Restore on another phone (§3.3, F13)

    static let restoreBanner = "Your memory is on another phone"
    static let restoreBannerDetail = "Restore it here from the encrypted backup with your recovery key."
    static let restoreAction = "Restore"
    static let restoreTitle = "Restore memory"
    static let restoreKeyFooter = "The 26-character key you saved when you moved your notes. Spaces and dashes don\u{2019}t matter."
    static let restoreNotTested = "Restoring on a new iPhone hasn\u{2019}t been tested yet."

    static func restoreFailed(_ code: String) -> String {
        switch code {
        case "decryptFailed": return "That key doesn\u{2019}t open this backup. Check it and try again. Nothing changed."
        default: return "Restoring didn\u{2019}t finish. Nothing changed. Try again."
        }
    }

    static func restoreDone(_ n: Int) -> String {
        n == 1 ? "1 note restored." : "\(grouped(n)) notes restored."
    }

    static let readOnlyLine = "This phone can read your memory but not change it. Only your main phone changes it."
    static let makePrimary = "Make this the main phone"
    static let makePrimaryDetail = "Then only this phone changes your memory. Use it when you no longer use the other phone."

    // MARK: Which person? (§9: asked on the phone, never on the lens)

    static let whichPersonTitle = "Which person?"
    static let whichPersonFooter = "These notes name someone more than one person shares. Choose who each is about, or leave it unlinked."
    static let leaveUnlinked = "Someone else · leave unlinked"

    // MARK: Forget everything (§7.3, D7)

    static func forgetAllTitle(notes: Int, people: Int, answers: Int) -> String {
        var parts: [String] = []
        if notes > 0 { parts.append(notes == 1 ? "1 note" : "\(grouped(notes)) notes") }
        if people > 0 { parts.append(people == 1 ? "1 person" : "\(people) people") }
        if answers > 0 { parts.append(answers == 1 ? "1 saved answer" : "\(answers) saved answers") }
        guard !parts.isEmpty else { return "Forget everything?" }
        return "Forget all " + parts.joined(separator: ", ") + "?"
    }

    static func forgetAllMessage(backup: MemoryBackupMode) -> String {
        let where_ = backupIsOn(backup) ? "this phone and the backup" : "this phone"
        return "Aster deletes them from \(where_) and destroys the key. You have 30 seconds to undo. Notes already used in conversations may be kept by OpenAI under its own retention."
    }

    static let forgetAllConfirm = "Forget everything"
    static let forgetAllSecondTap = "Tap again to forget everything"
    static let alsoDeleteHistory = "Also delete History"
    static let alsoDeleteHistoryDetail = "Off: your conversations stay in History, with their words, until History deletes them."
    /// s1023 journal (critique C13): Forget everything reaches the conversation journal only through "Also delete History".
    static let alsoDeleteHistoryOn = "Your conversations in History and the conversation journal are deleted too."
    static let alsoDeleteHistoryJournal = " The conversation journal, when it is on, keeps them too until you delete it."
    static let forgetAllAuthReason = "Confirm to forget everything Aster remembers."

    static func forgetAllPending(secondsLeft: Int) -> String { "Forgetting everything in \(max(0, secondsLeft)) s" }
    static let forgetAllDone = "Everything is forgotten on this phone."
    static let forgetAllUndone = "Nothing was forgotten."
    /// Review fix: Undo pressed after the vault had already wiped (it can't come back).
    static let forgetAllUndoFailed = "Couldn\u{2019}t undo: your memory was already forgotten."
    /// Wipe fixes (the skeptic's must-fix): Aster closed inside the 30 s window (or before its end ran), and the next launch did
    /// the rest he asked for (the memory itself goes at the vault's next unlock, §10.1). `history`: History was deleted now;
    /// `answersDeleted`: the saved answers from before are gone from Aster's server (false: Aster tries again at the next
    /// launch, the request is kept).
    static func forgetAllResumed(history: Bool, answersDeleted: Bool) -> String {
        let lead = "Aster closed during the 30 seconds."
        switch (history, answersDeleted) {
        case (true, true): return lead + " When it opened again it deleted your saved answers and History too."
        case (false, true): return lead + " When it opened again it deleted your saved answers too."
        case (true, false):
            return lead + " When it opened again it deleted History too. Your saved answers couldn\u{2019}t be deleted yet: "
                + "Aster tries again when it opens."
        case (false, false): return lead + " Your saved answers couldn\u{2019}t be deleted yet: Aster tries again when it opens."
        }
    }

    /// The 30 s window of §7.3.
    static let forgetAllUndoSeconds: Double = 30

    // MARK: Export (§7.4)

    static let exportPlacesWarning = "Includes exact locations. Anyone you share these files with can see where you saved them."
    static func exportNames(date: Date, calendar: Calendar = .current) -> (json: String, text: String) {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        let stamp = String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        return ("aster-memory-\(stamp).json", "aster-memory-\(stamp).txt")
    }

    // MARK: Saved answers (D9)

    static let savedAnswersTitle = "Saved answers"
    static let savedAnswersLives = "On Aster\u{2019}s server"
    static let savedAnswersDetail = "AI answers you saved. They\u{2019}re kept on Aster\u{2019}s server, which can read them, up to 50. Aster never uses them in conversations unless you ask for your saved answers."

    static func grouped(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_GB")
        return f.string(from: NSNumber(value: n)) ?? String(n)
    }
}

// MARK: - Rows and sections (§7.1)

struct MemoryRow: Equatable, Sendable, Identifiable {
    let id: UUID
    /// Exact text, with sealed spans as "••••" unless revealed.
    let text: String
    let dateLabel: String
    let isPrivate: Bool
    let hasSealed: Bool
    let pinned: Bool
    let kind: MemoryKind
    let personName: String?
    /// Patch M5 (SPEC §6 item 3): the origin chip ("Photos", "Conversation (auto)", "Typed", …).
    var origin: String = ""
}

struct MemoryPersonRow: Equatable, Sendable, Identifiable {
    let id: UUID
    let name: String
    let count: Int
    /// "Sam Patel (4)".
    var title: String { "\(name) (\(count))" }
}

struct MemoryExpiredRow: Equatable, Sendable, Identifiable {
    let id: UUID
    let text: String
    /// "Deleted in 5 h".
    let deletesIn: String
}

struct MemoryTabModel: Equatable, Sendable {
    var countLine: String
    var capacityNotice: String?
    var pinned: [MemoryRow]
    var people: [MemoryPersonRow]
    var recent: [MemoryRow]
    var expired: [MemoryExpiredRow]
    /// "Saved answers (12)", or nil when the server has no shelf.
    var savedAnswersTitle: String?
    var isEmpty: Bool { pinned.isEmpty && recent.isEmpty && expired.isEmpty }
}

enum MemoryPresentation {
    static let sealedDots = "\u{2022}\u{2022}\u{2022}\u{2022}"

    /// The Memory tab. `records` are live (the vault already drops expired and Undo-hidden ones),
    /// newest first is re-established here so the order never depends on the caller.
    static func tab(records: [MemoryRecord], expired: [MemoryRecord], persons: [MemoryPerson],
                    clipsCount: Int?, revealed: Set<UUID> = [], now: Date, calendar: Calendar = .current) -> MemoryTabModel {
        let live = records.filter { !$0.isExpired(at: now) }
        let names = Dictionary(persons.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let sorted = live.sorted { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
        let rows = sorted.map { row($0, personName: $0.personId.flatMap { names[$0] }, revealed: revealed.contains($0.id), now: now, calendar: calendar) }
        let pinned = rows.filter { $0.pinned && $0.kind == .preference }
        let recent = rows.filter { !($0.pinned && $0.kind == .preference) }
        var counts: [UUID: Int] = [:]
        for r in live { if let p = r.personId { counts[p, default: 0] += 1 } }
        let people = persons.compactMap { p -> MemoryPersonRow? in
            guard let n = counts[p.id], n > 0 else { return nil }
            return MemoryPersonRow(id: p.id, name: p.name, count: n)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let expiredRows = expired.sorted { ($0.expiresAt ?? now) > ($1.expiresAt ?? now) }.map {
            MemoryExpiredRow(id: $0.id, text: displayText($0, revealed: revealed.contains($0.id)), deletesIn: deletesIn($0, now: now))
        }
        return MemoryTabModel(countLine: MemoryPhoneCopy.countLine(live.count), capacityNotice: MemoryPhoneCopy.capacityNotice(live.count),
                              pinned: pinned, people: people, recent: recent, expired: expiredRows,
                              savedAnswersTitle: clipsCount.map { "\(MemoryPhoneCopy.savedAnswersTitle) (\($0))" })
    }

    static func row(_ r: MemoryRecord, personName: String?, revealed: Bool, now: Date, calendar: Calendar = .current) -> MemoryRow {
        MemoryRow(id: r.id, text: displayText(r, revealed: revealed), dateLabel: dateLabel(r, now: now, calendar: calendar),
                  isPrivate: r.isPrivate, hasSealed: r.hasSealedSpan, pinned: r.pinned, kind: r.kind, personName: personName,
                  origin: MemoryImportCopy.originChip(source: r.source, importOrigin: r.importOrigin))
    }

    /// Exact text; sealed spans become "••••" until the wearer taps (§2.4 "Phone list").
    static func displayText(_ r: MemoryRecord, revealed: Bool) -> String {
        guard !revealed, !r.sealedSpans.isEmpty else { return r.text }
        let chars = Array(r.text)
        var sealed = [Bool](repeating: false, count: chars.count)
        for span in r.sealedSpans {
            let lo = max(0, min(span.start, chars.count)), hi = max(lo, min(span.end, chars.count))
            for i in lo..<hi { sealed[i] = true }
        }
        var out = ""
        var i = 0
        while i < chars.count {
            if sealed[i] {
                out += sealedDots
                while i < chars.count, sealed[i] { i += 1 }
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    /// "today", "24 Sep", or "Saved before 1 Oct" for a migrated note with no known date.
    static func dateLabel(_ r: MemoryRecord, now: Date, calendar: Calendar = .current) -> String {
        if r.dateUnknown { return "Saved before \(shortDay(r.createdAt, now: now, calendar: calendar, relative: false))" }
        return DayLabel.memoryLabel(for: r.createdAt, now: now, calendar: calendar)
    }

    /// Patch A2: the provenance of a note Aster learned automatically from a conversation.
    static let learnedLabel = "Learned from a conversation"

    /// "Saved by voice · 29 Sep 07:10" in the zone the note was saved in (§7.1 detail).
    static func provenance(_ r: MemoryRecord, calendar: Calendar = .current) -> String {
        let how: String
        switch r.source {
        case .voiceAsked, .voiceAgreed, .saveThat: how = "Saved by voice"
        case .lensSave: how = "Saved on the lens"
        case .phoneTyped: how = "Added on the phone"
        case .phoneEdited: how = "Edited on the phone"
        case .migrated: how = "Moved from Aster\u{2019}s server"
        // Patch A2 (PATCH_A2_PLAN §5 X1 step 5): "Learned from a conversation · 1 Oct 21:40".
        // Patch M5 (SPEC §6 item 3): an imported fact is `.autoLearned` with `importOrigin`, labelled by the origin.
        case .autoLearned: how = r.importOrigin.map(MemoryImportCopy.provenance(importOrigin:)) ?? MemoryPresentation.learnedLabel
        }
        if r.dateUnknown { return "\(how) \u{00B7} date unknown" }
        var cal = calendar
        if let zone = TimeZone(identifier: r.timeZone) { cal.timeZone = zone }
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = cal.timeZone
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = "d MMM HH:mm"
        return "\(how) \u{00B7} \(f.string(from: r.source == .phoneEdited ? r.updatedAt : r.createdAt))"
    }

    /// "Used 3 times" (UsesLog keeps the last 20, so 20 reads "Used 20+ times"). nil when unused.
    static func usedLine(_ count: Int) -> String? {
        switch count {
        case ..<1: return nil
        case 1: return "Used once"
        case 20...: return "Used 20+ times"
        default: return "Used \(count) times"
        }
    }

    static func kindTitle(_ k: MemoryKind) -> String {
        switch k {
        case .fact: return "Fact"
        case .preference: return "Preference"
        case .place: return "Place"
        }
    }

    /// The expiry line on the detail screen (§10.2: only an expiry the wearer saw or asked for).
    static func expiryLine(_ r: MemoryRecord, now: Date, calendar: Calendar = .current) -> String {
        guard let at = r.expiresAt else { return "Doesn\u{2019}t expire" }
        if at <= now { return "Expired" }
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = calendar.isDate(at, inSameDayAs: now) ? "HH:mm" : "d MMM HH:mm"
        return calendar.isDate(at, inSameDayAs: now) ? "Expires today at \(f.string(from: at))" : "Expires \(f.string(from: at))"
    }

    /// Places are label-only this build (BUILD_PLAN decision 7): no fix is ever taken.
    static func placeLine(_ r: MemoryRecord) -> String? {
        guard r.kind == .place else { return nil }
        return r.place == nil ? "Saved \u{00B7} no location" : "Saved with a location (shown only on this phone)"
    }

    /// Expired items are deleted `expiredGraceSeconds` after they expire (§10.2).
    static func deletesIn(_ r: MemoryRecord, now: Date) -> String {
        guard let at = r.expiresAt else { return "Deleted soon" }
        let left = at.addingTimeInterval(MemoryLimits.expiredGraceSeconds).timeIntervalSince(now)
        if left <= 0 { return "Deleted soon" }
        if left < 3600 { return "Deleted in under an hour" }
        return "Deleted in \(Int((left / 3600).rounded(.down))) h"
    }

    /// Pin rules (D2): preferences only, at most 3. nil = allowed, else the reason shown.
    static func pinRefusal(_ r: MemoryRecord, pinnedCount: Int) -> String? {
        if r.pinned { return nil }
        if r.kind != .preference { return "Only preferences can be pinned." }
        if pinnedCount >= MemoryLimits.pinned { return "You can pin up to \(MemoryLimits.pinned). Unpin one first." }
        return nil
    }

    /// Search results in ranker order (same ranker as voice, §7.1), skipping hits the caller no
    /// longer has (e.g. a forget inside its Undo window).
    static func searchRows(hits: [MemoryRankedHit], records: [MemoryRecord], persons: [MemoryPerson],
                           revealed: Set<UUID> = [], now: Date, calendar: Calendar = .current) -> [MemoryRow] {
        let byId = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let names = Dictionary(persons.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        return hits.compactMap { hit in
            guard let r = byId[hit.recordId], !r.isExpired(at: now) else { return nil }
            return row(r, personName: r.personId.flatMap { names[$0] }, revealed: revealed.contains(r.id), now: now, calendar: calendar)
        }
    }

    /// What a save from the phone came back with, in one line (nil = saved, nothing to say).
    static func saveMessage(_ outcome: MemorySaveOutcome) -> String? {
        switch outcome {
        case .saved: return nil
        case .duplicate: return "Already saved."
        case .needsUpdateConfirmation: return nil
        case .refused(let e): return refusal(e)
        }
    }

    static func refusal(_ e: MemoryToolError) -> String {
        switch e {
        case .memoryOff: return "Memory is off. Turn it on to save."
        case .memoryLocked: return "Unlock your phone once to use memory."
        case .full: return "Memory is full. Forget something to save more."
        case .duplicate: return "Already saved."
        case .invalidArguments: return "That can\u{2019}t be saved. Keep it under \(MemoryPhoneCopy.grouped(MemoryLimits.typedText)) characters."
        default: return "Couldn\u{2019}t save that. Nothing changed."
        }
    }

    /// "Update this?" detail for a conflicting typed save (§5.4, D10).
    static func updateMessage(_ conflict: MemoryConflict, existing: MemoryRecord?) -> String {
        let old = existing.map { "It replaces \u{201C}\(displayText($0, revealed: false))\u{201D}." } ?? "It replaces an older note."
        if case .oldHeldMore(let note) = conflict.reason { return "\(old) \(note)." }
        return old
    }

    static func vaultStateLine(_ s: MemoryVaultState) -> String? {
        switch s {
        case .ready: return nil
        case .off: return "Memory is off."
        case .locked: return "Unlock your phone once to use memory."
        case .failed: return "Memory couldn\u{2019}t be opened on this phone. Nothing was deleted."
        }
    }

    // MARK: Dates

    static func shortDay(_ date: Date, now: Date, calendar: Calendar = .current, relative: Bool = true) -> String {
        if relative {
            if calendar.isDate(date, inSameDayAs: now) { return "today" }
        }
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_GB")
        f.setLocalizedDateFormatFromTemplate("d MMM")
        return f.string(from: date)
    }
}

// MARK: - Voice memos (Build A, docs/BUILD_A_PLAN.md §5 U item 3; owner U)

/// One line on Home for the voice memo: while it records (with Stop) and briefly after it.
struct HomeMemoLine: Equatable, Sendable {
    let text: String
    let channel: NoteChannel
    /// Stop ends the memo (`memo.stop(.phone)`), never the conversation.
    let showStop: Bool
    let accessibilityLabel: String
}

/// A memo in the Memos list.
struct MemoListRow: Equatable, Sendable, Identifiable {
    let id: String
    let title: String
    /// "Today 14:02 · 2:41 · 3 to-dos".
    let detail: String
}

/// Every word the phone says about voice memos. A memo mainly captures the wearer's own voice
/// through the glasses mic: how well other people are heard is measured, never claimed.
enum MemoPhoneCopy {
    /// How long "Memo saved" / "Memo not saved" stays on Home after the change [INF].
    static let lingerSeconds: Double = 30

    static let listTitle = "Voice memos"
    static let emptyLine = "Say \u{201C}Aster, record\u{201D} or pinch Record on your lens. Memos you record show here."
    static let footer = "Recorded with your glasses mic, which mostly picks up your own voice. How well other people are heard hasn\u{2019}t been measured yet. Stored encrypted on this phone with your memory."
    static let summaryTitle = "Summary"
    static let todosTitle = "To-dos"
    static let transcriptTitle = "Transcript"
    static let deleteButton = "Delete memo"
    static let deleteTitle = "Delete this memo?"
    static let deleteMessage = "Its summary, to-dos and transcript are deleted from this phone. This can\u{2019}t be undone."
    static let deleteFailed = "Couldn\u{2019}t delete the memo. Nothing changed."
    static let untitled = "Voice memo"
    static let stop = "Stop"

    /// "0:42", "12:05", "1:02:03" (never negative).
    static func elapsed(_ seconds: Double) -> String {
        let total = Int(max(0, seconds.isFinite ? seconds : 0).rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// "42 seconds", "2 minutes 5 seconds" (VoiceOver).
    static func spokenElapsed(_ seconds: Double) -> String {
        let total = Int(max(0, seconds.isFinite ? seconds : 0).rounded(.down))
        let m = total / 60, s = total % 60
        func unit(_ n: Int, _ w: String) -> String { n == 1 ? "1 \(w)" : "\(n) \(w)s" }
        if m == 0 { return unit(s, "second") }
        return s == 0 ? unit(m, "minute") : unit(m, "minute") + " " + unit(s, "second")
    }

    static func todoCount(_ n: Int) -> String {
        n == 0 ? "No to-dos" : n == 1 ? "1 to-do" : "\(n) to-dos"
    }

    /// The Memory tab's Memos row detail.
    static func rowDetail(count: Int) -> String {
        count == 0 ? "None yet" : count == 1 ? "1 memo" : "\(count) memos"
    }

    /// Home's memo line. Recording shows always (even with Voice memos switched off, so a running
    /// recording can always be stopped); saving, saved and failed only while Voice memos is on,
    /// and saved / failed only for `lingerSeconds` after they were seen.
    static func homeLine(phase: MemoPhase, changedAt: Double?, now: Double, memosOn: Bool) -> HomeMemoLine? {
        func recent() -> Bool {
            guard let changedAt else { return false }
            let age = now - changedAt
            return age >= 0 && age <= lingerSeconds
        }
        switch phase {
        case .idle:
            return nil
        case .recording(let since):
            let t = now - since
            return HomeMemoLine(text: "Recording \u{00B7} " + elapsed(t), channel: .status, showStop: true,
                                accessibilityLabel: "Recording a voice memo, " + spokenElapsed(t))
        case .processing:
            guard memosOn else { return nil }
            return HomeMemoLine(text: "Saving memo\u{2026}", channel: .status, showStop: false,
                                accessibilityLabel: "Saving the voice memo")
        case .saved(_, let todos):
            guard memosOn, recent() else { return nil }
            let text = todos > 0 ? "Memo saved \u{00B7} " + todoCount(todos) : "Memo saved"
            return HomeMemoLine(text: text, channel: .status, showStop: false, accessibilityLabel: text)
        case .failed:
            // The code is for logs; the phone says what happened in plain words.
            guard memosOn, recent() else { return nil }
            let text = "Memo not saved"
            return HomeMemoLine(text: text, channel: .degraded, showStop: false, accessibilityLabel: text)
        }
    }

    /// The list row for a memo (newest first is the vault's order).
    static func row(_ memo: VoiceMemo, now: Date, calendar: Calendar = .current) -> MemoListRow {
        let title = memo.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = [dateLine(memo.createdAt, now: now, calendar: calendar), elapsed(memo.durationSeconds),
                      todoCount(memo.todos.count)].joined(separator: " \u{00B7} ")
        return MemoListRow(id: memo.id, title: title.isEmpty ? untitled : title, detail: detail)
    }

    /// "Today 14:02", "Yesterday 09:10", "24 Sep 18:30".
    static func dateLine(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = calendar.locale ?? Locale(identifier: "en_GB")
        f.setLocalizedDateFormatFromTemplate("HH:mm")
        return DayLabel.label(for: date, now: now, calendar: calendar) + " " + f.string(from: date)
    }
}

// MARK: - Patch M5: send things to memory (docs/memory-import-m5/SPEC.md rev 2 §3.2, §6, §8; BUILD_PLAN P2, owner U)
//
// Every word the Memory page, the Add menu, the document rows, the timetable and Diagnostics say about imports.
// Pure (Foundation only), so M5MemoryPresentationTests can pin each SPEC §8 line. Honesty rules applied here:
// "Saved" only for `ImportAccept.accepted` (the vault committed the document rows); a `failed` document never
// reads "Reading…"; a document still `reading` after 14 days reads "Not read · Try again"; a guessed time is never
// shown as certain (hedged entries carry a dot and a reason). Nothing here logs titles, text or URLs.

enum MemoryImportCopy {
    // Results of the accept step (SPEC §3.5 step 1, §8).
    static let saved = "Saved"
    static let alreadySaved = "Already saved"
    static let memoryOff = "Couldn\u{2019}t save \u{00B7} Memory is off"
    static let documentsFull = "Memory full \u{00B7} Tidy up documents"
    static let tooManyItems = "Too many items \u{00B7} Up to 10 photos"
    static let pdfTooLarge = "PDF too large \u{00B7} Up to 25 MB"
    static let unsupported = "Couldn\u{2019}t save \u{00B7} Aster can\u{2019}t read that kind of file"
    static let couldntSave = "Couldn\u{2019}t save \u{00B7} Try again"

    // Share sheet (P1's extension shows these; pinned here so the wording has one home, SPEC §8).
    static let sentToAster = "Sent to Aster"
    static let couldntSend = "Couldn\u{2019}t send \u{00B7} Try again"
    static let openAsterOnce = "Open Aster once, then share again"

    // Document rows (SPEC §8).
    static let reading = "Reading\u{2026}"
    /// P5 sets `MemoryDocument.statusLine` to exactly this while a 404 from an old server keeps the job queued.
    static let waitingForServer = "Waiting for Aster\u{2019}s server update"
    static let notRead = "Not read \u{00B7} Try again"
    static let unreadable = "Couldn\u{2019}t read \u{00B7} Re-read"
    static let unreadableLens = "Couldn\u{2019}t read that photo \u{00B7} Try closer"
    static let locked = "Locked PDF \u{00B7} Unlock"
    static let needsSignIn = "Page needs sign-in \u{00B7} Share a screenshot"
    static let partial = "Some classes couldn\u{2019}t be read \u{00B7} Re-read"
    static let newerVersion = "Saved by a newer Aster \u{00B7} Update to see it"
    static let nothingFound = "Read \u{00B7} Nothing to remember"
    static let originalRemoved = "Original removed to save space"

    // Glasses and voice lines (SPEC §3.3, §8; P5 and P3 speak them).
    static let captureFailed = "Couldn\u{2019}t take the photo"
    static let cameraBusy = "Camera\u{2019}s busy, try again"
    static let lookMemoryFull = "Memory full \u{00B7} Tidy up on phone"
    static let cameraOffHere = "Camera\u{2019}s off here, share it from your phone."
    static let shareScreenshotInstead = "For timetables, share a screenshot instead"

    // Timetable (SPEC §2.4, §6, §8).
    static let termEndNotSet = "Term end not set"
    static let noEndDate = "No end date on this timetable"
    static let weeksNotApplied = "Week numbers not applied \u{00B7} Set week 1"
    static func whichWeek(firstLabel: String) -> String { "Which week is this? \u{00B7} This is Week \(firstLabel)" }
    static func thisIsWeek(_ label: String) -> String { "This is Week \(label)" }
    static let looksRight = "Looks right"
    static let derivedShortTitle = "Short title (derived)"

    /// A document still `reading` this long after it was saved reads "Not read · Try again" (SPEC §3.5 step 6).
    static let readGiveUpSeconds: TimeInterval = 14 * 86_400
    /// Documents shown before "Show all" (SPEC §6 item 4).
    static let collapsedDocuments = 5
    /// A replaced set stays restorable this long (SPEC §4.6 rule 3).
    static let restoreWindowSeconds: TimeInterval = 30 * 86_400
    /// The `.ics` export covers this many weeks (SPEC §6 item 7).
    static let exportWeeks = 16
    /// Raw size the Add menu reads into memory per file (SPEC §3.1 "Up to 25 MB").
    static let maxFileBytes = 25 * 1024 * 1024

    /// What the page says after `MemoryImporter.submit` (nil = nothing to say). Only `.accepted` says "Saved".
    static func acceptLine(_ result: ImportAccept) -> String? {
        switch result {
        case .accepted: return saved
        case .alreadySaved: return alreadySaved
        case .rereading: return reading
        case .refused(let why): return refusalLine(why)
        }
    }

    static func refusalLine(_ why: ImportRefusal) -> String {
        switch why {
        case .memoryOff: return memoryOff
        case .documentsFull: return documentsFull
        case .tooMany: return tooManyItems
        case .tooLarge: return pdfTooLarge
        case .unsupported: return unsupported
        case .failed, .unknown: return couldntSave
        }
    }

    // MARK: Origins (SPEC §6 item 3)

    /// The chip on a Recent row. Imported facts are `.autoLearned` + `importOrigin`, labelled by the origin.
    static func originChip(source: MemorySource, importOrigin: String?) -> String {
        if let o = importOrigin { return importChip(o) }
        switch source {
        case .autoLearned: return "Conversation (auto)"
        case .voiceAsked, .voiceAgreed, .saveThat, .lensSave: return "Voice"
        case .phoneTyped, .phoneEdited: return "Typed"
        case .migrated: return "Moved from server"
        }
    }

    static func importChip(_ origin: String) -> String {
        switch origin {
        case ImportOrigin.share: return "Shared"
        case ImportOrigin.photos: return "Photos"
        case ImportOrigin.files: return "Files"
        case ImportOrigin.paste: return "Pasted"
        case ImportOrigin.glasses: return "Glasses camera"
        case ImportOrigin.web: return "Web page"
        case ImportOrigin.ical: return "Calendar file"
        default: return "Imported"
        }
    }

    /// Detail footer for an imported fact ("Added from Photos · 2 Oct 09:10").
    static func provenance(importOrigin: String) -> String {
        switch importOrigin {
        case ImportOrigin.share: return "Shared to Aster"
        case ImportOrigin.photos: return "Added from Photos"
        case ImportOrigin.files: return "Added from Files"
        case ImportOrigin.paste: return "Pasted into Aster"
        case ImportOrigin.glasses: return "Seen with the glasses camera"
        case ImportOrigin.web: return "From a web page"
        case ImportOrigin.ical: return "From a calendar file"
        default: return "Imported"
        }
    }

    // MARK: Documents (SPEC §6 item 4, §8)

    static func kindTitle(_ k: DocKind) -> String {
        switch k {
        case .image: return "Photo"
        case .pdf: return "PDF"
        case .text: return "Text"
        case .url: return "Web page"
        case .ical: return "Calendar file"
        case .unknown: return "Item"
        }
    }

    static func documentTitle(_ d: MemoryDocument) -> String {
        let t = d.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? kindTitle(d.kind) : t
    }

    /// The status line of a document row. `entryCount` / `setKind` describe its schedule set when it has one.
    static func documentStatus(_ d: MemoryDocument, entryCount: Int?, setKind: ScheduleKind?, now: Date) -> String {
        switch d.status {
        case .reading:
            if now.timeIntervalSince(d.createdAt) >= readGiveUpSeconds { return notRead }
            return d.statusLine == waitingForServer ? waitingForServer : reading
        case .done:
            return doneLine(entryCount: d.scheduleSetId == nil ? nil : entryCount, setKind: setKind, facts: d.factIds.count)
        case .partial: return partial
        case .unreadable: return unreadable
        case .locked: return locked
        case .needsSignIn: return needsSignIn
        case .failed: return notRead
        case .unknown: return newerVersion
        }
    }

    /// "Timetable · 10 classes" / "3 facts" (SPEC §8 "Done").
    static func doneLine(entryCount: Int?, setKind: ScheduleKind?, facts: Int) -> String {
        if let n = entryCount, n > 0 {
            let noun = setNoun(setKind ?? .classes)
            return "\(noun.title) \u{00B7} \(n) \(n == 1 ? noun.one : noun.many)"
        }
        switch facts {
        case 0: return nothingFound
        case 1: return "1 fact"
        default: return "\(facts) facts"
        }
    }

    static func setNoun(_ k: ScheduleKind) -> (title: String, one: String, many: String) {
        switch k {
        case .classes: return ("Timetable", "class", "classes")
        case .work: return ("Rota", "shift", "shifts")
        case .sport: return ("Schedule", "session", "sessions")
        case .other, .unknown: return ("Schedule", "event", "events")
        }
    }

    enum DocAction: Equatable, Sendable { case reread, unlock, none }

    /// The one action a document row offers for its state (the "· Re-read" / "· Unlock" half of the line).
    static func documentAction(_ d: MemoryDocument, now: Date) -> DocAction {
        switch d.status {
        case .failed, .unreadable, .partial: return .reread
        case .locked: return .unlock
        case .reading: return now.timeIntervalSince(d.createdAt) >= readGiveUpSeconds ? .reread : .none
        default: return .none
        }
    }

    /// A `webcal:` or `.ics` link shows "Import now" and "Subscribe in Calendar" (SPEC §3.4).
    static func isFeedLink(_ url: String?) -> Bool {
        guard let u = url?.trimmingCharacters(in: .whitespaces).lowercased(), !u.isEmpty else { return false }
        if u.hasPrefix("webcal:") { return true }
        let path = u.split(separator: "?").first.map(String.init) ?? u
        return u.hasPrefix("https:") && path.hasSuffix(".ics")
    }

    /// The `webcal:` form of a feed link for "Subscribe in Calendar".
    static func subscribeURL(_ url: String) -> String {
        let u = url.trimmingCharacters(in: .whitespaces)
        if u.lowercased().hasPrefix("webcal:") { return u }
        if u.lowercased().hasPrefix("https://") { return "webcal://" + u.dropFirst("https://".count) }
        return u
    }

    /// Newest first; the order never depends on the store.
    static func sortedDocuments(_ docs: [MemoryDocument]) -> [MemoryDocument] {
        docs.sorted { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
    }

    // MARK: Waiting, backup, key (SPEC §3.1, §2.5, §2.6)

    /// "1 shared item waiting · Read now". With import unavailable (flag off, memory off or not ready) the row says
    /// so instead of offering a read (BUILD_PLAN §5): it never implies a save.
    static func waitingLine(count: Int, importAvailable: Bool) -> String? {
        guard count > 0 else { return nil }
        let head = count == 1 ? "1 shared item waiting" : "\(count) shared items waiting"
        return head + " \u{00B7} " + (importAvailable ? "Read now" : memoryOff)
    }

    /// Review fix: "1 shared item couldn't be opened · Share it again" (nil when none were dropped).
    static func droppedLine(count: Int) -> String? {
        guard count > 0 else { return nil }
        let head = count == 1 ? "1 shared item couldn\u{2019}t be opened" : "\(count) shared items couldn\u{2019}t be opened"
        return head + " \u{00B7} Share it again"
    }

    /// "Backup full · N items only on this phone" when any row was refused with `409 memory_full`.
    static func backupFullLine(refused: Int) -> String? {
        guard refused > 0 else { return nil }
        return "Backup full \u{00B7} \(refused == 1 ? "1 item" : "\(MemoryPhoneCopy.grouped(refused)) items") only on this phone"
    }

    static let keyAppOnly = "Key: app only"
    static let keyNotRead = "Key: not read"

    /// Diagnostics › Memory: the master key item's `kSecAttrAccessGroup` read back (SPEC §2.6). The app's own group
    /// is `<10-character team id>.app.aster.pocket`; anything else is a problem line naming the group.
    static func keyAccessLine(report: String?) -> String {
        guard let g = report?.trimmingCharacters(in: .whitespaces), !g.isEmpty else { return keyNotRead }
        let parts = g.split(separator: ".", maxSplits: 1).map(String.init)
        if parts.count == 2, parts[1] == "app.aster.pocket", parts[0].count == 10,
           parts[0].allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) {
            return keyAppOnly
        }
        return "Key: in group \(g) \u{00B7} not app only"
    }

    // MARK: Schedule sets (SPEC §6 item 2, §8)

    /// "Autumn term 2026 timetable · 10 classes · until 11 Dec", or "… · Term end not set".
    static func setTitle(_ s: ScheduleSet, entryCount: Int) -> String {
        let noun = setNoun(s.kind)
        let label = s.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? noun.title : s.label
        let count = "\(entryCount) \(entryCount == 1 ? noun.one : noun.many)"
        return [label, count, untilPart(s)].joined(separator: " \u{00B7} ")
    }

    static func untilPart(_ s: ScheduleSet) -> String {
        guard s.validToSource != .cap, let to = s.validTo, let day = MemoryScheduleDates.shortDay(iso: to) else {
            return termEndNotSet
        }
        return "until \(day)"
    }

    /// The quiet lines under a set row (never questions; the entries are used at once).
    static func setNotices(_ s: ScheduleSet, entries: [ScheduleEntry]) -> [String] {
        var out: [String] = []
        if !s.anchored, entries.contains(where: { $0.weeks != nil }) { out.append(weeksNotApplied) }
        if let c = s.cycle, c.anchorMonday == nil { out.append(whichWeek(firstLabel: c.labels.first ?? "A")) }
        return out
    }

    static func canRestore(_ s: ScheduleSet, now: Date) -> Bool {
        guard s.status == .replaced, let at = s.replacedAt else { return false }
        return now.timeIntervalSince(at) < restoreWindowSeconds
    }

    /// "Replaced · Restore until 1 Nov".
    static func replacedLine(_ s: ScheduleSet, calendar: Calendar = .current) -> String {
        guard let at = s.replacedAt else { return "Replaced" }
        return "Replaced \u{00B7} Restore until " + MemoryPresentation.shortDay(at.addingTimeInterval(restoreWindowSeconds), now: .distantPast,
                                                                                    calendar: calendar, relative: false)
    }

    /// Why an entry is hedged: the reason next to its dot (SPEC §8 "Hedged entry").
    static func checkReasonLine(_ r: CheckReason?) -> String {
        switch r {
        case .single: return "Only one reader saw this"
        case .notPrinted: return "Time not printed, read from the grid"
        case .weeks: return "Week numbers not applied"
        case .edited: return "Your edit, kept from the old timetable"
        case .note: return "Changed by a newer note"
        case .cycle: return "Week A or B not set"
        case .unknown, .none: return "Check this"
        }
    }

    /// "12:00?" for a hedged time (SPEC §8), the plain time otherwise.
    static func timeLabel(_ hhmm: String, hedged: Bool) -> String { hedged ? hhmm + "?" : hhmm }

    static let weekdayNames = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
    static let weekdayShort = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]

    static func weekdayName(_ iso: Int) -> String { (1...7).contains(iso) ? weekdayNames[iso - 1] : "Day" }
    static func weekdayShortName(_ iso: Int) -> String { (1...7).contains(iso) ? weekdayShort[iso - 1] : "?" }

    /// File names for the M5 export additions.
    static func exportNames(date: Date, calendar: Calendar = .current) -> (documents: String, ics: String, originals: String) {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        let stamp = String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        return ("aster-documents-\(stamp).json", "aster-timetable-\(stamp).ics", "aster-originals-\(stamp).zip")
    }
}

/// Settings › Lens (owner P2; P3 reads `lensDaySummary`).
enum LensDaySummaryCopy {
    static let title = "Day summary on the first dashboard"
    static let footer = "The first time the lens shows your dashboard each day, it starts with today\u{2019}s classes and events."
}

// MARK: - Dates in a set's zone (ISO `YYYY-MM-DD`, SPEC §2.4)

enum MemoryScheduleDates {
    static func calendar(_ timeZone: String) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: timeZone) ?? .current
        c.locale = Locale(identifier: "en_GB")
        c.firstWeekday = 2
        return c
    }

    static func iso(_ date: Date, timeZone: String) -> String {
        let c = calendar(timeZone).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Midnight of an ISO day in the zone; nil when malformed.
    static func date(iso: String, timeZone: String) -> Date? {
        let p = iso.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3, (1...12).contains(p[1]), (1...31).contains(p[2]) else { return nil }
        let cal = calendar(timeZone)
        guard let d = cal.date(from: DateComponents(year: p[0], month: p[1], day: p[2])),
              cal.component(.day, from: d) == p[2] else { return nil }
        return d
    }

    /// The Monday (00:00) of the week holding `date`, in the zone.
    static func monday(of date: Date, timeZone: String) -> Date {
        let cal = calendar(timeZone)
        let start = cal.startOfDay(for: date)
        let weekday = cal.component(.weekday, from: start) // 1 = Sunday
        let back = (weekday + 5) % 7
        return cal.date(byAdding: .day, value: -back, to: start) ?? start
    }

    /// "11 Dec" for an ISO day (no zone shift: the day as printed).
    static func shortDay(iso: String) -> String? {
        guard let d = date(iso: iso, timeZone: "UTC") else { return nil }
        let f = DateFormatter()
        f.calendar = calendar("UTC")
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = "d MMM"
        return f.string(from: d)
    }

    /// "Week of 5 Oct".
    static func weekTitle(monday: Date, timeZone: String) -> String {
        let f = DateFormatter()
        f.calendar = calendar(timeZone)
        f.timeZone = f.calendar.timeZone
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = "d MMM"
        return "Week of " + f.string(from: monday)
    }

    /// Minutes after midnight for "HH:MM"; nil when malformed.
    static func minutes(_ hhmm: String) -> Int? {
        let p = hhmm.split(separator: ":")
        guard p.count == 2, p[0].count <= 2, p[1].count == 2, let h = Int(p[0]), let m = Int(p[1]),
              (0...23).contains(h), (0...59).contains(m) else { return nil }
        return h * 60 + m
    }

    static func hhmm(minutes: Int) -> String {
        let m = max(0, min(minutes, 23 * 60 + 59))
        return String(format: "%02d:%02d", m / 60, m % 60)
    }
}

// MARK: - Week view (SPEC §6 item 2)

/// One block on the week grid. The resolver (P3's `ScheduleResolver.week`, wired by the integrator) produces these for
/// a dated week; without it the page shows the stored weekly pattern, labelled as such.
struct MemoryWeekItem: Equatable, Sendable, Identifiable {
    let entryId: UUID
    let setId: UUID
    /// ISO weekday 1 (Mon) … 7 (Sun).
    let weekday: Int
    let start: String
    let end: String
    let title: String
    var location: String?
    var group: String?
    var hedged: Bool
    var checkReason: CheckReason?

    var id: String { "\(entryId.uuidString)-\(weekday)-\(start)" }
}

enum MemoryTimetablePresentation {
    /// The grid window (SPEC §6: 08:00-20:00), widened when an entry falls outside it.
    static let dayStartMinutes = 8 * 60
    static let dayEndMinutes = 20 * 60

    /// The weekly pattern as stored: every weekday entry, hidden groups skipped, hedged when `check`. Used only when no
    /// resolver is wired; the screen then says weeks, cycles and dates are not applied.
    static func patternItems(set: ScheduleSet, entries: [ScheduleEntry]) -> [MemoryWeekItem] {
        let hidden = Set(set.hiddenGroups)
        return entries.compactMap { e in
            guard let wd = e.weekday, (1...7).contains(wd) else { return nil }
            if let g = e.group, hidden.contains(g) { return nil }
            return MemoryWeekItem(entryId: e.id, setId: set.id, weekday: wd, start: e.start, end: e.end, title: e.title,
                                  location: e.location, group: e.group, hedged: e.check, checkReason: e.check ? e.checkReason : nil)
        }
        .sorted { ($0.weekday, $0.start, $0.title) < ($1.weekday, $1.start, $1.title) }
    }

    /// Mon-Fri, plus Saturday / Sunday when used.
    static func visibleWeekdays(_ items: [MemoryWeekItem]) -> [Int] {
        var days = [1, 2, 3, 4, 5]
        if items.contains(where: { $0.weekday == 6 }) { days.append(6) }
        if items.contains(where: { $0.weekday == 7 }) { days.append(7) }
        return days
    }

    /// The hour window shown: 08:00-20:00, widened to whole hours around any entry outside it.
    static func window(_ items: [MemoryWeekItem]) -> (start: Int, end: Int) {
        var lo = dayStartMinutes, hi = dayEndMinutes
        for i in items {
            if let s = MemoryScheduleDates.minutes(i.start) { lo = min(lo, s / 60 * 60) }
            if let e = blockEnd(i) { hi = max(hi, (e + 59) / 60 * 60) }
        }
        return (lo, min(hi, 24 * 60))
    }

    /// Review fix: "24:00" (ends at midnight) and an overnight end (before the start) draw to the end of the day.
    static func blockEnd(_ i: MemoryWeekItem) -> Int? {
        if i.end.trimmingCharacters(in: .whitespaces) == "24:00" { return 24 * 60 }
        guard let e = MemoryScheduleDates.minutes(i.end) else { return nil }
        if let s = MemoryScheduleDates.minutes(i.start), e <= s { return 24 * 60 }
        return e
    }

    /// Where a block sits, as fractions of the window (top, height); nil when its times are malformed.
    static func frame(_ i: MemoryWeekItem, window: (start: Int, end: Int)) -> (top: Double, height: Double)? {
        guard let s = MemoryScheduleDates.minutes(i.start), let e = blockEnd(i), e > s,
              window.end > window.start else { return nil }
        let span = Double(window.end - window.start)
        let top = Double(max(s, window.start) - window.start) / span
        let bottom = Double(min(e, window.end) - window.start) / span
        guard bottom > top else { return nil }
        return (top, bottom - top)
    }

    /// Distinct groups for the chips (only when the set `hasParallel`).
    static func groups(set: ScheduleSet, entries: [ScheduleEntry]) -> [String] {
        guard set.hasParallel else { return [] }
        return Array(Set(entries.compactMap { $0.group?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// "09:00-11:00 · B12 · Lab Group A".
    static func detailLine(_ i: MemoryWeekItem) -> String {
        var parts = [MemoryImportCopy.timeLabel(i.start, hedged: i.hedged) + "\u{2013}" + i.end]
        if let l = i.location, !l.isEmpty { parts.append(l) }
        if let g = i.group, !g.isEmpty { parts.append(g) }
        return parts.joined(separator: " \u{00B7} ")
    }
}

// MARK: - Edits from the Memory page (pure; P5's store writes the results)

enum MemoryWeeksInput: Equatable, Sendable {
    case everyWeek
    case ranges([ClosedRange<Int>])
    case invalid
}

enum MemoryScheduleEdits {
    static let weeksHelp = "Use week numbers like 1-5, 7-11, or leave empty for every week."

    /// "Looks right" clears the hedge (SPEC §6 item 2). Nothing else changes.
    static func looksRight(_ e: ScheduleEntry) -> ScheduleEntry {
        var e = e
        e.check = false
        e.checkReason = nil
        return e
    }

    /// A wearer edit: marked `edited` (so a re-read carries it over, SPEC §4.6 rule 4) and no longer hedged.
    static func edited(_ e: ScheduleEntry) -> ScheduleEntry {
        var e = e
        e.edited = true
        e.check = false
        e.checkReason = nil
        return e
    }

    /// Tap a group chip: hide it at once, tap again to show it (stored in `hiddenGroups`).
    static func toggleGroup(_ s: ScheduleSet, group: String) -> ScheduleSet {
        var s = s
        if let i = s.hiddenGroups.firstIndex(of: group) { s.hiddenGroups.remove(at: i) } else { s.hiddenGroups.append(group) }
        return s
    }

    /// "This is Week A" on the shown week: anchors the cycle and clears the `cycle` hedge. Returns the set and the
    /// entries that changed.
    static func anchorCycle(_ s: ScheduleSet, entries: [ScheduleEntry], monday: String, slot: Int) -> (ScheduleSet, [ScheduleEntry]) {
        var s = s
        guard var c = s.cycle, slot >= 0, slot < max(c.length, 1) else { return (s, []) }
        c.anchorMonday = monday
        c.anchorSlot = slot
        s.cycle = c
        let changed = entries.filter { $0.check && $0.checkReason == .cycle }.map(looksRight)
        return (s, changed)
    }

    /// "Set week 1": anchors the printed week numbers and clears the `weeks` hedge on entries that have them.
    static func setWeek1(_ s: ScheduleSet, entries: [ScheduleEntry], monday: String) -> (ScheduleSet, [ScheduleEntry]) {
        var s = s
        s.week1Monday = monday
        s.anchored = true
        let changed = entries.filter { $0.check && $0.checkReason == .weeks && $0.weeks != nil }.map(looksRight)
        return (s, changed)
    }

    /// Valid from / to. Setting an end date the wearer chose makes it `edited` (no longer the 16-week cap).
    static func setValidity(_ s: ScheduleSet, from: String?, to: String?) -> ScheduleSet {
        var s = s
        s.validFrom = from
        if to != s.validTo {
            s.validTo = to
            s.validToSource = to == nil ? .cap : .edited
        }
        return s
    }

    /// "1-5, 7-11" / "3" / "" (every week). Anything else is invalid and is not saved.
    static func parseWeeks(_ text: String) -> MemoryWeeksInput {
        let t = text.replacingOccurrences(of: "\u{2013}", with: "-").replacingOccurrences(of: "\u{2014}", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return .everyWeek }
        var out: [ClosedRange<Int>] = []
        for part in t.split(separator: ",") {
            let bits = part.split(separator: "-", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard (1...2).contains(bits.count), let a = Int(bits[0]), (1...60).contains(a) else { return .invalid }
            let b = bits.count == 2 ? Int(bits[1]) : a
            guard let b, (a...60).contains(b) else { return .invalid }
            out.append(a...b)
        }
        return .ranges(out)
    }

    static func weeksText(_ ranges: [ClosedRange<Int>]?) -> String {
        (ranges ?? []).map { $0.lowerBound == $0.upperBound ? "\($0.lowerBound)" : "\($0.lowerBound)-\($0.upperBound)" }
            .joined(separator: ", ")
    }

    /// nil = can be saved; else the line shown under the editor.
    static func validate(_ e: ScheduleEntry) -> String? {
        if e.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Add a title." }
        if e.title.count > ScheduleEntry.titleChars { return "Keep the title under \(ScheduleEntry.titleChars) characters." }
        if (e.location ?? "").count > ScheduleEntry.locationChars { return "Keep the place under \(ScheduleEntry.locationChars) characters." }
        if (e.notes ?? "").count > ScheduleEntry.notesChars { return "Keep the notes under \(ScheduleEntry.notesChars) characters." }
        guard let s = MemoryScheduleDates.minutes(e.start), let en = MemoryScheduleDates.minutes(e.end) else { return "Set a start and an end." }
        if en <= s { return "The end must be after the start." }
        if let w = e.weekday, !(1...7).contains(w) { return "Choose a day." }
        return nil
    }
}

// MARK: - Export additions (SPEC §6 item 7)

/// One occurrence for the `.ics` export (built from the resolver by the integrator's wiring).
struct MemoryICSEvent: Equatable, Sendable {
    let uid: String
    let start: Date
    let end: Date
    let title: String
    var location: String?
    var hedged: Bool = false
}

enum MemoryICS {
    /// A VCALENDAR of the given occurrences, times in UTC, CRLF lines folded at 75 octets. A hedged occurrence says so in
    /// its title and description, so the export never shows a guessed time as certain.
    static func build(events: [MemoryICSEvent], stamp: Date) -> String {
        var lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Aster//Memory export//EN", "CALSCALE:GREGORIAN"]
        for e in events.sorted(by: { ($0.start, $0.uid) < ($1.start, $1.uid) }) {
            lines.append("BEGIN:VEVENT")
            lines.append("UID:" + escape(e.uid) + "@aster.local")
            lines.append("DTSTAMP:" + utc(stamp))
            lines.append("DTSTART:" + utc(e.start))
            lines.append("DTEND:" + utc(e.end))
            lines.append("SUMMARY:" + escape(e.hedged ? e.title + " (time not certain)" : e.title))
            if let l = e.location, !l.isEmpty { lines.append("LOCATION:" + escape(l)) }
            if e.hedged { lines.append("DESCRIPTION:" + escape("Aster wasn't sure of this time. Check it on the timetable.")) }
            lines.append("END:VEVENT")
        }
        lines.append("END:VCALENDAR")
        return lines.map(fold).joined(separator: "\r\n") + "\r\n"
    }

    static func utc(_ d: Date) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f.string(from: d)
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ";", with: "\\;")
            .replacingOccurrences(of: ",", with: "\\,").replacingOccurrences(of: "\r\n", with: "\\n")
            .replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\r", with: "\\n")
    }

    /// RFC 5545 §3.1: lines longer than 75 octets continue on a line starting with one space (never inside a character).
    static func fold(_ line: String) -> String {
        var out = "", count = 0, limit = 75
        for ch in line {
            let n = String(ch).utf8.count
            if count + n > limit {
                out += "\r\n "
                count = 1
                limit = 75
            }
            out.append(ch)
            count += n
        }
        return out
    }
}

/// `documents[]` and `schedules[]` for the export (metadata and read text; originals only in the optional zip).
enum MemoryImportExport {
    struct Document: Encodable {
        let id: UUID
        let origin: String
        let kind: String
        let title: String
        let kindGuess: String?
        let summary: String?
        let createdAt: Date
        let status: String
        let pageCount: Int?
        let url: String?
        let text: String?
    }

    struct Schedule: Encodable {
        let set: ScheduleSet
        let entries: [ScheduleEntry]
    }

    struct Payload: Encodable {
        let documents: [Document]
        let schedules: [Schedule]
    }

    static func json(documents: [MemoryDocument], texts: [UUID: String], snapshot: ScheduleSnapshot) throws -> Data {
        let docs = MemoryImportCopy.sortedDocuments(documents).map {
            Document(id: $0.id, origin: $0.importOrigin, kind: $0.kind.rawValue, title: $0.title, kindGuess: $0.kindGuess,
                     summary: $0.summary, createdAt: $0.createdAt, status: $0.status.rawValue, pageCount: $0.pageCount,
                     url: $0.url, text: texts[$0.id])
        }
        let schedules = snapshot.sets.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
            .map { Schedule(set: $0, entries: snapshot.entries[$0.id] ?? []) }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return try enc.encode(Payload(documents: docs, schedules: schedules))
    }
}

// MARK: - Add menu jobs (SPEC §3.2; pure parts)

enum MemoryAddJobs {
    /// Pasted text: a lone `https:` / `webcal:` link becomes a URL item (a feed link goes to the iCal path, SPEC §3.4);
    /// anything else is text. nil for empty text.
    static func pastedTextItem(_ text: String) -> ImportJobItem? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if !t.contains(where: { $0.isWhitespace }), let u = URL(string: t), let scheme = u.scheme?.lowercased(),
           ["https", "http", "webcal"].contains(scheme), u.host != nil {
            return urlItem(t)
        }
        return ImportJobItem(kind: .text, uti: "public.plain-text", name: nil, data: nil, fileURL: nil, text: t, url: nil, sha256: nil)
    }

    static func urlItem(_ url: String) -> ImportJobItem {
        let feed = MemoryImportCopy.isFeedLink(url)
        return ImportJobItem(kind: feed ? .ical : .url, uti: feed ? "com.apple.ical.ics" : "public.url", name: nil, data: nil,
                             fileURL: nil, text: nil, url: url, sha256: nil)
    }

    /// The Share Extension's count rule applied to the Add menu: ≤ 10 images and ≤ 3 PDFs per job.
    static func countRefusal(_ items: [ImportJobItem]) -> ImportRefusal? {
        if items.filter({ $0.kind == .image }).count > ImportJob.maxImages { return .tooMany }
        if items.filter({ $0.kind == .pdf }).count > ImportJob.maxPDFs { return .tooMany }
        return nil
    }

    /// Files: `ical` when every item is a calendar file, else `files` (SPEC §3.2 table).
    static func fileOrigin(_ items: [ImportJobItem]) -> String {
        !items.isEmpty && items.allSatisfy({ $0.kind == .ical }) ? ImportOrigin.ical : ImportOrigin.files
    }

    static func job(origin: String, items: [ImportJobItem], now: Date, timeZone: String) -> ImportJob {
        ImportJob(id: UUID(), origin: origin, createdAt: now, timezone: timeZone, items: items)
    }
}
