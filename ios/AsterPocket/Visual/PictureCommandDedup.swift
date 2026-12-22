// Patch M4 "double next" guard (docs/visuals-m4/SPEC.md §4.5, §2.3 item 6; BUILD_PLAN P3 item 7). Owner: V.
// Step 0 froze the signature below; owner V implements the rule, owner R's ToolDelegate calls `decide` once
// (wired by the integrator in Step 6, through `PictureLookup.decideModelCommand(_:turn:)`, which also records a
// model command that ran), and logs `picture_cmd_dedup` when it returns `.drop`.
//
// runN2 09:57:56: the wearer said "next"; the phone paged to picture 2 AND the model ran `show_image next` in the
// same turn, which showed picture 3 (picture 2 was skipped). The rule, whichever side runs first:
// - the phone handled a picture command in turn T → a model `show_image next/again` in T is dropped and the model
//   is told what is on the lens ("picture 2 of 3 shown");
// - the model ran `show_image next/again` in turn T first → the phone does not advance again for its own "next" /
//   "back" in T (`phoneMayRun`).
// `show` (a new ask) always runs. Turns are keys chosen by the caller (the realtime input item id).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests via project.yml).

import Foundation

/// When the phone already handled a picture command ("next", "back", "zoom in", ...) in this turn, a model
/// `show_image next/again` from the same turn is dropped and the model is told what is on the lens instead.
struct PictureCommandDedup: Equatable, Sendable {
    enum Decision: Equatable, Sendable {
        /// Run the model's `show_image` as asked.
        case run
        /// Drop it; `note` is the tool result text for the model ("picture 2 of 3 shown").
        case drop(note: String)
    }

    /// The last phone-handled picture command: its turn key, the picture now shown (1-based) and the set size.
    private(set) var handledTurn: String?
    private(set) var shownIndex = 0
    private(set) var shownOf = 0
    /// The last turn in which a model `show_image next/again` ran.
    private(set) var modelTurn: String?

    init() {}

    /// The phone consumed a picture command in `turn` and picture `index` of `of` is now on the lens.
    mutating func notePhoneCommand(turn: String, index: Int, of: Int) {
        handledTurn = turn
        shownIndex = index
        shownOf = of
    }

    /// A model `show_image` ran in `turn` (only next / again matter for the phone side).
    mutating func noteModelCommand(_ action: PictureAction, turn: String) {
        guard action != .show else { return }
        modelTurn = turn
    }

    /// What to do with a model `show_image` in `turn`: `.show` always runs; `.next` / `.again` in a turn whose
    /// picture command the phone already handled are dropped with the note of what is on the lens.
    func decide(_ action: PictureAction, turn: String) -> Decision {
        guard action != .show, !turn.isEmpty, handledTurn == turn, shownIndex > 0, shownOf > 0 else { return .run }
        return .drop(note: Self.note(index: shownIndex, of: shownOf))
    }

    /// May the phone run its own "next" / "back" in `turn`? Not when the model already moved the picture in it.
    func phoneMayRun(turn: String) -> Bool {
        turn.isEmpty || modelTurn != turn
    }

    /// The note for the model, e.g. "picture 2 of 3 shown".
    static func note(index: Int, of: Int) -> String { "picture \(index) of \(of) shown" }
}
