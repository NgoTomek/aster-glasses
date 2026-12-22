// Lens copy: the state words and button labels (LENS_EXPERIENCE.md §2.6). Owner: L (Build A,
// docs/BUILD_A_PLAN.md §4). `StateWord.text` and `LensAction.label` (Shared/ExperienceTypes.swift,
// coordinator-frozen) read these, so STABILITY_SPEC §4.1 / §4.3 copy changes stay in this file.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// Build A (package L): the STABILITY_SPEC §4.1 words (Hearing, Starting, Retrying: <= 9 characters,
// `LensBudget.stateWord`) and §4.3 labels (Retry, Again, Quiet, End, Seen: <= 7 characters,
// `LensBudget.button`). The same words are used on the lens, the phone and the Live Activity
// (LENS_EXPERIENCE §2.6). These are copy changes for the founder to confirm (BUILD_A_PLAN F-A4).
// Voice phrases ("try again", "last card", "go quiet") are parsed elsewhere and never read `label`.

import Foundation

enum LensCopy {
    static func stateWord(_ w: StateWord) -> String {
        switch w {
        case .connecting: return "Starting"
        case .looking: return "Looking"
        case .listening: return "Listening"
        case .hearing: return "Hearing"
        case .thinking: return "Thinking"
        case .working: return "Working"
        case .speaking: return "Speaking"
        case .micOff: return "Mic off"
        case .reconnecting: return "Retrying"
        case .offline: return "Offline"
        case .recording: return "Recording"
        }
    }

    static func action(_ a: LensAction) -> String {
        switch a {
        case .talk: return "Talk"
        case .pause: return "Pause"
        case .stop: return "Stop"
        case .done: return "Done"
        case .hide: return "Hide"
        case .cancel: return "Cancel"
        case .next: return "Next"
        case .more: return "More"
        case .gotIt: return "Got it"
        case .endList: return "End"
        case .sources: return "Sources"
        case .lastCard: return "Again"
        case .save: return "Save"
        case .update: return "Update"
        case .notNow: return "Not now"
        case .undo: return "Undo"
        case .forget: return "Forget"
        case .tryAgain: return "Retry"
        case .retryMic: return "Retry"
        case .confirmSeen: return "Seen"
        case .goQuiet: return "Quiet"
        case .speak: return "Speak"
        case .approve: return "Approve"
        case .decline: return "Decline"
        case .record: return "Record"
        // The renderer draws the option (or its number) from the `choices` card
        // (`LensChoices.buttonLabel`); these are fallbacks only.
        case .choiceA: return "1"
        case .choiceB: return "2"
        // Build B Activity panel (BUILD_B_PLAN §3.1, owner T): opens the newest done task's card.
        case .open: return "Open"
        // Patch M4 (SPEC §4.3, §4.5; BUILD_PLAN Step 0). LensBudget.button is 7 characters, so the SPEC's
        // "Zoom out" is "Smaller" on the lens (the voice parser accepts both words, owner V).
        case .zoomIn: return "Zoom"
        case .zoomOut: return "Smaller"
        case .bigger: return "Bigger"
        case .close: return "Close"
        case .prev: return "Prev"
        // Wave 2 capture (docs/wave2/capture-design.md §2.6): the capture card's primary.
        case .add: return "Add"
        }
    }
}
