// Wave 2 capture C9 (docs/wave2/capture-design.md §6 and §2.8-§2.9 with its Critique M9 and M12; the build plan's C9): the
// phone's capture words and the state behind them.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
// - `CaptureSettingsCopy`: Settings › Personal › Add from camera (UI/CaptureSettingsSection.swift) and Developer › Capture
//   (UI/DeveloperSettingsView.swift). The footer says founder decision CAP-1 as built (C2's CaptureAskOrAdd: a clear
//   single date goes in at once, with Undo; anything unsure, several dates or a reminder with no date waits for his
//   pinch), not the design's older "adds it when you pinch Add", and "Needs Camera look." while Seeing is off. It claims
//   nothing about speed or the glasses. The access rows say Full access, Add only, Off or Not asked; Allow asks iOS only
//   on his tap, through C7's writer. Developer › Capture reader and Capture stream count as developer settings
//   (AppModel.developerOverrides; Reset developer settings puts them back), as leave-now's do; his own settings never do.
// - `CaptureInboxCopy`: Home's "To add" list (UI/CaptureInboxView.swift): one row per waiting capture with its events,
//   why it waits, Add (one per event when there are several) or Open Settings (access off), and Dismiss; after an add
//   from the phone, its Undo for 60 s; after a tap that added nothing, one line for 8 s. A private event's title stays
//   off Home (the History card's rule, `CaptureMessage.isPrivate`); a place is never shown there.
// - `CapturePhoneOutcome`, `CapturePhoneUndoOutcome` and `CapturePhoneState`: what an add or an Undo from the phone came to,
//   and what Home's list keeps of it (RAM only; Forget everything clears it, as the inbox's own wipe clears the items).
// Every add and Undo goes through C7's writer and C8's capture run (ConversationController+Capture). Capture stays off by
// default (ExperienceSettings.captureCalendar). Nothing here logs, and nothing here has run on the phone or the glasses.

import Foundation

// MARK: - Settings › Personal › Add from camera, Developer › Capture

/// What an access row's button does.
enum CaptureAccessAction: String, Equatable, Sendable {
    /// Never asked: iOS asks now, on his tap, with Aster in front (C7's writer asks from nowhere else).
    case allow
    /// Off (denied or restricted): only iPhone Settings can turn it on.
    case openSettings
}

/// One access row: "Calendar access · Full access", "Reminders access · Not asked" with Allow.
struct CaptureAccessRow: Equatable, Sendable, Identifiable {
    var id: String { want.rawValue }
    var want: CaptureWant
    var title: String
    var value: String
    /// An add can go in with this access (CaptureWriteRules.mayWrite).
    var ok: Bool
    var action: CaptureAccessAction?
}

enum CaptureSettingsCopy {
    static let toggleTitle = "Add from camera"
    static let askFirstTitle = "Ask before adding"
    static let alertTitle = "Alert for new events"
    static let calendarAccessTitle = "Calendar access"
    static let remindersAccessTitle = "Reminders access"
    static let needsCameraLook = "Needs Camera look."

    /// The footer: what he says, CAP-1 as built (or pinch-first with "Always"), and where the photo goes. "Needs Camera
    /// look." while Seeing is off.
    static func footer(askFirst: CaptureAskFirst, cameraLookOn: Bool) -> String {
        let ask = askFirst == .always
            ? "Nothing goes in until you pinch Add."
            : "A clear single date goes in at once, with Undo; anything unsure, several dates or a reminder with no date "
                + "waits for your pinch."
        let text = "Say \u{201C}add this to my calendar\u{201D} or \u{201C}remind me about this\u{201D} while you look at a poster, "
            + "letter or ticket. Aster takes one photo and reads the date from it. " + ask
            + " The photo goes to Aster\u{2019}s server to be read and isn\u{2019}t kept; Privacy \u{203A} What leaves your "
            + "phone says who reads it."
        return cameraLookOn ? text : text + " " + needsCameraLook
    }

    /// "Ask before adding" (CAP-1; the default stays Only when unsure).
    static let askFirstOptions: [CaptureAskFirst] = [.whenUnsure, .always]
    /// "Alert for new events" (CAP-4; the default stays 1 hour before).
    static let alertOptions: [CaptureAlert] = [.off, .atTime, .hourBefore, .dayBefore]

    static let accessFooter = "Allow asks iOS once, here, with Aster open. Add only adds events but can\u{2019}t read them "
        + "back. Off: turn it on in iPhone Settings \u{203A} Aster."

    /// Full access, Add only (calendar write-only), Off (denied or restricted), Not asked.
    static func accessValue(_ access: CalendarAccess) -> String {
        switch access {
        case .full: return "Full access"
        case .writeOnly: return "Add only"
        case .denied, .restricted: return "Off"
        case .undetermined: return "Not asked"
        }
    }

    static func accessRow(_ want: CaptureWant, _ access: CalendarAccess) -> CaptureAccessRow {
        let ok = CaptureWriteRules.mayWrite(want, access: access)
        let action: CaptureAccessAction? = ok ? nil : (access == .undetermined ? .allow : .openSettings)
        return CaptureAccessRow(want: want, title: want == .reminder ? remindersAccessTitle : calendarAccessTitle,
                                value: accessValue(access), ok: ok, action: action)
    }

    static func actionTitle(_ action: CaptureAccessAction) -> String {
        action == .allow ? "Allow" : "Open iPhone Settings"
    }

    // MARK: Developer › Capture

    static let developerTitle = "Capture"
    static let readerTitle = "Capture reader"
    static let streamTitle = "Capture stream"
    static let developerFooter = "Capture reader: Auto reads each photo through the import route today (the capture route "
        + "comes with the server update); Import route only stays on it, for comparing and rolling back. Capture stream: "
        + "the camera stream a capture\u{2019}s photo comes from, High \u{00B7} 7 fps by default; when it is refused, "
        + "Medium \u{00B7} 15 fps is tried once. Not tested on glasses."

    /// Developer › Capture's settings that differ from their defaults, for AppModel.developerOverrides (the
    /// LeaveSettingsCopy.developerOverrides pattern). His own settings (Add from camera, Ask before adding, the alert) are
    /// never listed.
    static func developerOverrides(_ x: ExperienceSettings) -> [String] {
        let d = ExperienceSettings()
        var out: [String] = []
        if x.captureReader != d.captureReader { out.append("capture reader " + x.captureReader.title.lowercased()) }
        if x.captureStream != d.captureStream { out.append("capture stream " + x.captureStream.title.lowercased()) }
        return out
    }

    /// AppModel.resetDeveloperSettings: the same settings back to their defaults; his own stay as he set them.
    static func resetDeveloper(_ x: inout ExperienceSettings) {
        let d = ExperienceSettings()
        x.captureReader = d.captureReader
        x.captureStream = d.captureStream
    }
}

// MARK: - An add or an Undo from the phone

/// What one add from the phone (Home's "To add" list, or the notice's open) came to.
enum CapturePhoneOutcome: Equatable, Sendable {
    /// Written through C7's writer: the add's Undo (C8's open add, by its run id) and what went in, as History says it.
    case added(runId: String, summary: String)
    /// Calendar (Reminders) access is off: it waits on the list.
    case accessOff(CaptureWant)
    /// Access was never asked and iOS could not ask now: it waits on the list.
    case notAsked(CaptureWant)
    /// EventKit took it but could not find it again: it may be in Calendar already, so it is never offered again.
    case mayHaveAdded(CaptureWant)
    /// Nothing went in: it waits on the list as a failed write.
    case failed
    /// Several events: his pick on the list (the notice's open adds only an item of one).
    case choose
    /// Not there any more (added, dismissed, its 24 h, Forget everything), or another add of it runs.
    case gone

    /// `capture_phone.code` and `capture_done.why` ("phone_" + code): never what was written.
    var code: String {
        switch self {
        case .added: return "added"
        case .accessOff: return "access_off"
        case .notAsked: return "not_asked"
        case .mayHaveAdded: return "may_have_added"
        case .failed: return "failed"
        case .choose: return "choose"
        case .gone: return "gone"
        }
    }
}

enum CapturePhoneUndoOutcome: Equatable, Sendable {
    case removed
    /// "Remove it in Calendar", "Remove it in Reminders".
    case failed(line: String)
    /// No longer the open add (a newer add, the lens's Undo, Forget everything).
    case stale
}

/// What Home's "To add" list keeps of the phone's last add or Undo, beyond the inbox's items. RAM only.
struct CapturePhoneState: Equatable, Sendable {
    /// How long the Undo of an add from the phone stays on Home (a spoken "undo"'s own window).
    static let undoSeconds = CaptureTiming.undoVoiceWindow
    /// How long the outcome of a tap that added nothing stays.
    static let messageSeconds: Double = 8
    /// How long the notice's tap waits for Aster in front with the phone unlocked before it asks (as the camera notice's
    /// CameraNoticeBook.openWaitSeconds).
    static let noticeOpenSeconds: Double = 30

    struct Undo: Equatable, Sendable {
        var runId: String
        var summary: String
        var at: Date
    }

    /// The item an add from the phone runs for.
    private(set) var adding: String?
    /// An Undo from the phone runs.
    private(set) var undoing = false
    private(set) var undo: Undo?
    private(set) var message: String?
    private(set) var messageAt: Date?

    init() {}

    /// Every button waits while an add or an Undo runs.
    var busy: Bool { adding != nil || undoing }

    /// An add starts for this item: false while another add or an Undo runs.
    mutating func beginAdd(_ id: String) -> Bool {
        guard !busy else { return false }
        adding = id
        message = nil
        messageAt = nil
        return true
    }

    mutating func finishAdd(_ outcome: CapturePhoneOutcome, at: Date) {
        adding = nil
        if case .added(let runId, let summary) = outcome {
            undo = Undo(runId: runId, summary: summary, at: at)
            message = nil
            messageAt = nil
            return
        }
        say(CaptureInboxCopy.message(outcome), at: at)
    }

    /// The Undo starts: false while an add or another Undo runs, or when none is shown.
    mutating func beginUndo(now: Date) -> Undo? {
        guard !busy, let shown = undoShown(now: now) else { return nil }
        undoing = true
        return shown
    }

    mutating func finishUndo(_ outcome: CapturePhoneUndoOutcome, at: Date) {
        undoing = false
        undo = nil
        say(CaptureInboxCopy.undoMessage(outcome), at: at)
    }

    /// A line after a tap (Dismiss says nothing; the row goes).
    mutating func say(_ text: String?, at: Date) {
        message = text
        messageAt = text == nil ? nil : at
    }

    /// Forget everything: nothing of the last add stays on Home.
    mutating func wipe() {
        self = CapturePhoneState()
    }

    /// The Undo while its window lasts.
    func undoShown(now: Date) -> Undo? {
        guard let undo, now.timeIntervalSince(undo.at) < Self.undoSeconds else { return nil }
        return undo
    }

    func messageShown(now: Date) -> String? {
        guard let message, let at = messageAt, now.timeIntervalSince(at) < Self.messageSeconds else { return nil }
        return message
    }
}

// MARK: - Home's "To add" list

/// One event of a waiting capture.
struct CaptureInboxEventRow: Equatable, Sendable, Identifiable {
    var id: Int { index }
    /// Its place in the item: the Add of an item of several adds this one.
    var index: Int
    /// "Sat 31 Oct · 10:00–18:00 · Northbridge Hackathon"; a private event's title is left out ("Private event").
    var text: String
}

enum CaptureInboxButton: String, Equatable, Sendable {
    /// Add (asks for access on the tap when it was never asked).
    case add
    /// Calendar (Reminders) access is off: iPhone Settings.
    case openSettings
}

struct CaptureInboxRow: Equatable, Sendable, Identifiable {
    var id: String
    var want: CaptureWant
    var events: [CaptureInboxEventRow]
    /// "Calendar · The lens card timed out".
    var why: String
    /// "+2 more on the photo": dated items the reader saw that the list does not have.
    var more: String?
    /// nil: it adds by itself when the phone unlocks (Dismiss still cancels it).
    var button: CaptureInboxButton?
}

struct CaptureInboxBlock: Equatable, Sendable {
    var title: String
    var rows: [CaptureInboxRow]
    /// After an add from the phone: "Added to calendar · Sat 31 Oct · 10:00–18:00 · Northbridge Hackathon", with Undo.
    var added: String?
    /// After a tap that added nothing, or an Undo: one line.
    var message: String?
    /// An add or an Undo runs: every button waits.
    var busy: Bool
}

enum CaptureInboxCopy {
    static let title = "To add"
    static let add = "Add"
    static let dismiss = "Dismiss"
    static let undo = "Undo"
    static let openSettings = "Open Settings"
    static let adding = "Adding\u{2026}"

    /// The list, or nil when there is nothing to show (no item waits, no Undo open, no fresh line): Home is unchanged. The
    /// c9 fix-up: an item past its 24 h (CaptureInboxBook.lifetime) never shows, though the inbox has not swept it yet; and
    /// (the skeptic's nit) the Undo of an add from the phone shows only while `undoOpen` says that add is still the open
    /// Undo (the lens's Undo, a newer add or Forget everything takes it).
    static func block(items: [CaptureInboxItem], state: CapturePhoneState, access: (CaptureWant) -> CalendarAccess,
                      context: CaptureCard.Context, undoOpen: (String) -> Bool = { _ in true }) -> CaptureInboxBlock? {
        let added = state.undoShown(now: context.now).flatMap { undoOpen($0.runId) ? $0.summary : nil }
        let message = state.messageShown(now: context.now)
        let waiting = items.filter { context.now.timeIntervalSince($0.parkedAt) < CaptureInboxBook.lifetime }
        guard !waiting.isEmpty || added != nil || message != nil else { return nil }
        let rows = waiting.map { row($0, access: access($0.want), context: context) }
        return CaptureInboxBlock(title: title, rows: rows, added: added, message: message, busy: state.busy)
    }

    static func row(_ item: CaptureInboxItem, access: CalendarAccess, context: CaptureCard.Context) -> CaptureInboxRow {
        let events = item.captureEvents.enumerated().map { offset, event in
            CaptureInboxEventRow(index: offset, text: eventText(event, want: item.want, context: context))
        }
        let button: CaptureInboxButton?
        if item.reason == .locked {
            button = nil
        } else if access == .denied || access == .restricted || (item.want == .reminder && access == .writeOnly) {
            button = .openSettings
        } else {
            button = .add
        }
        return CaptureInboxRow(id: item.id, want: item.want, events: events,
                               why: target(item.want) + " \u{00B7} " + reason(item.reason, want: item.want),
                               more: item.more > 0 ? more(item.more) : nil, button: button)
    }

    /// The date and time as the lens shows them, then the title, unless it is private (never the place).
    static func eventText(_ event: CaptureEvent, want: CaptureWant, context: CaptureCard.Context) -> String {
        let item = CaptureCard.item(event, want: want, in: context)
        let title = event.isPrivate ? (want == .reminder ? "Private reminder" : "Private event") : item.title
        return item.hero + " \u{00B7} " + title
    }

    static func target(_ want: CaptureWant) -> String { want == .reminder ? "Reminders" : "Calendar" }

    /// Why it waits, in a few words.
    static func reason(_ reason: CaptureInboxReason, want: CaptureWant) -> String {
        switch reason {
        case .expired: return "The lens card timed out"
        case .superseded: return "Another card took the lens"
        case .newTopic: return "You moved on"
        case .lensOff: return "The lens was off"
        case .noConversation: return "The conversation ended"
        case .permission: return want == .reminder ? "Needs Reminders access" : "Needs Calendar access"
        case .writeFailed: return "Couldn\u{2019}t add it"
        case .locked: return CaptureCard.Copy.deferred
        }
    }

    static func more(_ count: Int) -> String { "+\(count) more on the photo" }

    /// The line after an add from the phone that added nothing (an add says itself in the Undo line).
    static func message(_ outcome: CapturePhoneOutcome) -> String? {
        switch outcome {
        case .added, .gone: return nil
        case .accessOff(let want):
            return (want == .reminder ? "Reminders access" : "Calendar access") + " is off for Aster. Open Settings to turn it on."
        case .notAsked(let want):
            return "Couldn\u{2019}t ask for " + (want == .reminder ? "Reminders" : "Calendar") + " access just now. Try again."
        case .mayHaveAdded(let want):
            return want == .reminder ? "Check your reminders: it may be there already." : "Check your calendar: it may be there already."
        case .failed: return "Couldn\u{2019}t add it. Try again."
        case .choose: return "Pick which one to add."
        }
    }

    static func undoMessage(_ outcome: CapturePhoneUndoOutcome) -> String? {
        switch outcome {
        case .removed: return CaptureCard.Copy.removed + "."
        case .failed(let line): return "Couldn\u{2019}t remove it. " + line + "."
        case .stale: return nil
        }
    }
}
