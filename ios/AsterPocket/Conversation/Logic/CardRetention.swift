// Patch M2 C5 (FIX_PLAN rank 16, M2-B.4; audit concurrency F4, lens L3, voice V8). Owner: C.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). I-C1: LensController (owner V) asks
// `CardRetention.shouldClear` before the "new topic" clear. A card whose own reply was never heard (its
// expected speech ended with `cancel`, the wearer spoke over it) or that has been on screen for less than
// 7 s of non-speech is NOT wiped by the next answer; V demotes it to the Lens v2 Kept / secondary row.
// fac0e3b5 02:41:51.802 -> 02:41:57.181: the unheard Pret price card was cleared after 5.7 s while the
// wearer was still talking, and "show it again" then found nothing.
// "show that again" (VoiceCommand.showAgain) brings the kept card back (I-V3 `reshowLastKept`), else the
// last finished task's stored result. Nothing here is hardware-verified; 7 s is a starting value [M].

import Foundation

enum CardRetention {
    /// Seconds of non-speech on screen a card needs before a new topic may clear it. [M]
    static let minimumSeenSeconds: Double = 7

    /// Clear reasons this policy governs; any other reason (Done, replaced, timer, looking, …) clears.
    static let governedReasons: Set<String> = ["new_topic"]

    /// I-C1. `heard`: the card's reply was heard (false after `card_expect_speech_timeout cause:cancel`).
    /// `onScreenNonSpeech`: seconds the card was up while nobody was speaking.
    static func shouldClear(heard: Bool, onScreenNonSpeech: Double, reason: String) -> Bool {
        guard governedReasons.contains(reason) else { return true }
        guard heard else { return false }
        return onScreenNonSpeech >= minimumSeenSeconds
    }

    /// The `card_expect_speech_timeout` cause that marks a card unheard.
    static func unheard(expectSpeechCause cause: String) -> Bool { cause == "cancel" }
}

/// Patch M2 C5: what "show that again" does, in order (pure decision; the controller acts).
enum ShowAgainPlan: Equatable, Sendable {
    /// V's kept card (I-V3) came back.
    case keptCard
    /// The card cleared less than 2 min ago came back (LensController.showAgain).
    case lastCard
    /// The newest finished task's stored result goes up again (ToolRouter.presentStoredResult).
    case storedResult(taskId: String)
    /// Nothing to show: the model answers ("I don't have that one any more").
    case nothing

    static func decide(keptReshown: Bool, lastCardShown: Bool, newestResultTaskId: String?) -> ShowAgainPlan {
        if keptReshown { return .keptCard }
        if lastCardShown { return .lastCard }
        if let id = newestResultTaskId { return .storedResult(taskId: id) }
        return .nothing
    }
}
