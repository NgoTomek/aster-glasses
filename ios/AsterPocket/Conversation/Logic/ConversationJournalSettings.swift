// s1023 journal (J1, J4; docs/s1023/journal-design.md §9-§10 and critique C14): when the conversation journal records,
// the one-time move of the founder's install to "Keep all" + journal on, the Developer copy, and the one helper every
// retention string goes through.
// PURE (Foundation only; compiled into AsterPocketTests). Nothing here is hardware-verified.

import Foundation

enum ConversationJournalPolicy {
    /// The journal records while it is on AND History keeps transcripts: History "Off" means keep no transcripts, so
    /// the journal pauses then (its files stay until the wearer deletes them).
    static func enabled(_ x: ExperienceSettings) -> Bool { x.conversationJournal && x.historyRetention != .off }

    /// J3: with memory or the vault off the archive never opens, so History alone is backfilled (at once). With both on,
    /// History waits for the archive and is merged into its pass (a forgotten line never comes back through History).
    /// s1023 review: an archive left on this phone from before (`archiveOnDisk`) holds the forgotten notes' shapes, so
    /// History waits for it too, until memory and the vault are back on (History keeps the forgotten words by design).
    static func historyOnlyBackfill(_ x: ExperienceSettings, archiveOnDisk: Bool = false) -> Bool {
        !(x.memoryEnabled && x.flagMemoryVault) && !archiveOnDisk
    }
}

/// Applied ONCE (`journalMigrated`) at settings load, before History exists: Personal use moves History to Keep all and
/// turns the journal on. A later change in
/// Settings sticks; a non-personal install is only marked migrated. A separate flag, not a `PersonalProfile` version.
enum ConversationJournalMigration {
    @discardableResult
    static func applyIfNeeded(_ x: inout ExperienceSettings) -> Bool {
        guard !x.journalMigrated else { return false }
        x.journalMigrated = true
        if x.personalUse {
            x.historyRetention = .all
            x.conversationJournal = true
        }
        return true
    }
}

enum ConversationJournalCopy {
    static let sectionTitle = "Conversation journal"
    static let toggle = "Conversation journal"
    static let deleteButton = "Delete the conversation journal"
    static let deleteConfirm = "Delete every conversation in the journal from this phone?"
    static let footer = "Keeps every conversation as text on this phone (Files \u{203A} Aster \u{203A} conversations) until you "
        + "delete it, so development sessions can read what was really said. Codes read [sealed]; off the record is never "
        + "kept. Copied to a Mac only when the phone is plugged in and pulled. Paused while History is off."

    static func status(conversations: Int, on: Bool) -> String {
        let n = conversations == 1 ? "1 conversation" : "\(conversations) conversations"
        return on ? "\(n) on this phone" : "Off \u{00B7} \(n) on this phone"
    }
}

extension HistoryRetention {
    /// Where a retention is shown (each keeps its existing wording for Off and the day choices).
    enum KeptStyle: Sendable { case privacy, home, footer, line }

    /// Critique C14: every place that shows History's retention goes through here. `days` is `HistoryRetention.days`
    /// (nil = Off, `keepAllDays` = Keep all). Keep all is honest about History's own cap (the newest 300
    /// conversations); the conversation journal keeps the rest when it is on.
    static func keptText(days: Int?, _ style: KeptStyle) -> String {
        guard let days else {
            switch style {
            case .privacy: return "Not kept (history off)"
            case .home: return "History is off"
            case .footer: return "History is off."
            case .line: return "History off \u{00B7} nothing kept"
            }
        }
        if days >= keepAllDays {
            let cap = "\(HistoryRetentionLimits.maxConversations)"
            switch style {
            case .privacy: return "On this phone until you delete it (the newest \(cap) conversations)"
            case .home: return "On this phone \u{00B7} until deleted (newest \(cap))"
            case .footer: return "The newest \(cap) conversations are kept on this phone until you delete them."
            case .line: return "Kept on this phone \u{00B7} newest \(cap)"
            }
        }
        let span = days == 1 ? "1 day" : "\(days) days"
        switch style {
        case .privacy: return "\(span) on this phone"
        case .home: return "On this phone \u{00B7} \(span)"
        case .footer: return "Kept on this phone for \(span)."
        case .line: return "Kept on this phone \u{00B7} \(span)"
        }
    }
}

/// History's own bounds, as pure values (`HistoryStore` uses the same numbers).
enum HistoryRetentionLimits {
    static let maxConversations = 300
    static let maxLinesPerConversation = 400
}
