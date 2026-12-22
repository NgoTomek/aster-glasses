// Wave 2 capture C8 (docs/wave2/capture-design.md §2.4 F8, §2.6, §2.8 and §7 with its Critique B4, M11, M12 and M14; the
// build plan's C8): the capture run's own decisions, as plain rules. ConversationController+Capture acts on them; C2's
// rules (CapturePolicy.swift) decide the guard, the claim, ask-or-add, the command gate, the timing and the lines.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
// - `CaptureCardClear`: what a capture card leaving the lens means (LensController's clear reasons). The reading card's
//   Hide (or another card over it) keeps the read going, and the result card still goes up. An asking card (Add, a pick)
//   that ran out, was replaced, lost the lens to a camera's Looking, or that he moved on from waits on the phone; one
//   still up when the conversation ended waits there too. Forget everything drops it, never parks it. The cards after a
//   decision (Added, Removed, "Adds when you unlock") decide nothing when they go.
// - `CaptureProblemCopy`: the problem cards (F8; LensContent.problem): the fact, the way out, and whether Retry (a new
//   photo, RetryTarget.capture, 30 s) is offered. Fixed words: never a title or a place; only "That date has passed" shows
//   a date (the latest one, as the design's way out).
// - `CaptureWriteStep`: what one write's outcome means for the writes of one decision (critique M11): written; the phone
//   locked (this and every later item wait for the unlock: his pinch stays the consent); access needed or off; taken by
//   EventKit but not found again (it may be in Calendar: never a plain "Try again" that could add it twice); failed.
// - `CaptureOutcome`: `capture_done`'s outcome codes (design §7).
// Nothing here logs, and nothing here is hardware-verified.

import Foundation

// MARK: - A capture card leaving the lens

enum CaptureClearAction: Equatable, Sendable {
    /// Nothing to do: the card decided nothing (Added, Removed, "Adds when you unlock"), or the run cleared it itself.
    case none
    /// The reading card went (Hide, or another card over it): the read goes on and the result card still goes up.
    case readOn
    /// The undecided item waits on the phone, for this reason.
    case park(CaptureInboxReason)
    /// Forget everything: the item is dropped, never parked.
    case drop
}

enum CaptureCardClear {
    /// The run's own clears (a decision made, a cancel): never a park.
    static let decidedReason = "capture_decided"
    static let cancelledReason = "capture_cancelled"

    /// What the clear of a capture card at `stage` means, by LensController's clear reason.
    static func action(reason: String, stage: CaptureCard.Stage) -> CaptureClearAction {
        if reason == "forget_everything" { return .drop }
        switch stage {
        case .reading: return .readOn
        case .added, .removed, .deferred: return .none
        case .confirm, .choose: break
        }
        switch reason {
        case decidedReason, cancelledReason:
            return .none
        case "ttl", "pinned_expired", "stale":
            return .park(.expired)
        case "new_topic", "new_topic_kept", "new_task", "new_task_kept", "stale_topic", "task_progress", "task_result":
            return .park(.newTopic)
        case "conversation_ended":
            return .park(.noConversation)
        default:
            // "replaced" (a newer card), "looking" (a camera took the lens), or anything new: a card nobody decided on is
            // never lost.
            return .park(.superseded)
        }
    }
}

// MARK: - Problem cards (design §2.4 F8)

/// One problem card: `LensContent.problem(glyph: .exclamationTriangle, fact:, wayOut:)`, rail Retry · Done or Done.
struct CaptureProblemCard: Equatable, Sendable {
    var fact: String
    var wayOut: String
    /// Retry · Done (a new photo for the same ask); otherwise Done alone.
    var retry: Bool
}

enum CaptureProblemCopy {
    /// The read found nothing to add, or could not read the photo.
    static func card(_ problem: CaptureProblem, thisYear: Int) -> CaptureProblemCard {
        switch problem {
        case .noDate: return CaptureProblemCard(fact: "No date found", wayOut: "Try closer, then ask again", retry: true)
        case .unreadable: return CaptureProblemCard(fact: "Couldn't read it", wayOut: "Move closer · Try again", retry: true)
        case .readFailed: return CaptureProblemCard(fact: "Couldn't read it", wayOut: "No connection · Try again", retry: true)
        case .passed(let latest):
            return CaptureProblemCard(fact: "That date has passed", wayOut: CaptureClock.dayLabel(latest, year: latest.year != thisYear),
                                      retry: false)
        case .timetable: return CaptureProblemCard(fact: "That's a timetable", wayOut: "Add one event at a time", retry: false)
        }
    }

    /// The line the phone may say for it (CaptureSpeech decides when: with the lens up, never).
    static func moment(_ problem: CaptureProblem) -> CaptureSpeech.Moment {
        switch problem {
        case .noDate: return .noDate
        case .unreadable: return .unreadable
        case .readFailed: return .readFailed
        case .passed: return .passed
        case .timetable: return .timetable
        }
    }

    /// Calendar (Reminders) access denied or restricted: the item waits on the phone.
    static func accessOff(_ want: CaptureWant) -> CaptureProblemCard {
        CaptureProblemCard(fact: want == .reminder ? "Reminders access off" : "Calendar access off",
                           wayOut: "iPhone Settings › Aster", retry: false)
    }

    static func accessOffMoment(_ want: CaptureWant) -> CaptureSpeech.Moment { want == .reminder ? .remindersDenied : .calendarDenied }

    /// Access was never asked and Aster cannot ask now (in the background, or the phone locked): the generic notice.
    static let allowOnPhone = CaptureProblemCard(fact: "Allow on your phone", wayOut: "Tap the notice to finish", retry: false)

    /// The save failed with nothing written: the item waits on the phone.
    static let writeFailed = CaptureProblemCard(fact: "Couldn't add it", wayOut: "Try again on your phone", retry: false)

    /// EventKit took the save but it could not be found again: it may be there already.
    static func mayHaveAdded(_ want: CaptureWant) -> CaptureProblemCard {
        CaptureProblemCard(fact: want == .reminder ? "Check your reminders" : "Check your calendar",
                           wayOut: "It may be there already", retry: false)
    }

    /// Undo could not remove it (CaptureWriteRules' line is the way out).
    static func removeFailed(_ want: CaptureWant) -> CaptureProblemCard {
        CaptureProblemCard(fact: "Couldn't remove it", wayOut: CaptureWriteRules.removeFailedLine(want), retry: false)
    }
}

// MARK: - One decision's writes (critique M11)

enum CaptureWriteStep: Equatable, Sendable {
    /// Written (or found again by its identifier): the next item.
    case next(CaptureWriteRef)
    /// The phone is locked: this and every later item wait for the unlock (the identifier this save returned, if any).
    case deferAll(identifier: String?)
    /// Calendar or Reminders access is needed first (undetermined) or off (denied, restricted).
    case needsAccess(CalendarAccess)
    /// EventKit took the save but it could not be found again: it may be in Calendar (never "Try again").
    case mayHaveAdded
    /// Nothing went in, with the writer's code.
    case failed(String)

    static func of(_ outcome: CaptureWriteOutcome) -> CaptureWriteStep {
        switch outcome {
        case .written(let ref): return .next(ref)
        case .deferred(let identifier): return .deferAll(identifier: identifier)
        case .notAllowed(let access): return .needsAccess(access)
        case .failed(let code): return code == "no_identifier" || code == "not_found" ? .mayHaveAdded : .failed(code)
        }
    }
}

// MARK: - capture_done (design §7)

enum CaptureOutcome: String, Equatable, Sendable, CaseIterable {
    case added, cancelled
    /// It waits on the phone (the inbox), or for the unlock.
    case pending
    case failed, refused
}
