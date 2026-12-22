// Choice buttons on the lens (Build A A21; docs/BUILD_A_PLAN.md D9, §3.4 item 3). Owner: L.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Aster offered 2-4 options
// (`show_card` kind choices). The rail rule allows 2 focus targets, so:
// - options 1 and 2 are the rail buttons `choiceA` / `choiceB`. A button shows the option text when
//   it fits a button label (<= 7 characters, STABILITY_SPEC §4.3), else its number ("1", "2");
// - the plate shows the short prompt, then numbered meta rows for every option the buttons do not
//   show in full, and options 3-4 (chosen by voice: "say 3"). At most 3 plate rows, so the card
//   fits the lens with its stacked rail (LENS_EXPERIENCE §2.4 hard rule) [HW H1];
// - the focused primary is option 1 (a choice is never destructive; a stray pinch is undone by
//   saying the other option).
// A pinch is fed back to the model by ConversationController+Choices.swift.

import Foundation

enum LensChoices {
    static let minOptions = 2
    static let maxOptions = 4
    /// Model budget per option (the show_card schema, BUILD_A_PLAN §3.3.5).
    static let optionLimit = 20
    /// Prompt budget (the model is told "5 words or fewer").
    static let promptWords = 5
    /// Plate rows below the prompt (meta rows), so the card meets the hard rule with a stacked rail.
    static let maxOptionRows = 2

    /// The label of the button for option `index` (0 or 1): the option itself when it is a short
    /// button label, else its number. Never cut: a long option is named by its number and listed
    /// on the plate.
    static func buttonLabel(_ option: String, index: Int) -> String {
        LensText.visibleLength(option) <= LensBudget.button && !option.isEmpty ? option : "\(index + 1)"
    }

    /// Button labels of a `choices` frame (empty for every other frame). The renderer, the mirror
    /// and the rail-width rule all read these, so the three never disagree.
    static func buttonLabels(for frame: LensFrame) -> [LensAction: String] {
        guard case .choices(_, let options, _)? = frame.content else { return [:] }
        return buttonLabels(options: options)
    }

    static func buttonLabels(options: [String]) -> [LensAction: String] {
        var out: [LensAction: String] = [:]
        if options.count > 0 { out[.choiceA] = buttonLabel(options[0], index: 0) }
        if options.count > 1 { out[.choiceB] = buttonLabel(options[1], index: 1) }
        return out
    }

    /// The label a lens button shows: the option text for a choice button, else the action's label.
    static func label(_ action: LensAction, in frame: LensFrame) -> String {
        buttonLabels(for: frame)[action] ?? action.label
    }

    /// The option a button picks: (1-based number, text), or nil when the frame has no such option.
    static func pick(_ index: Int, in content: LensContent?) -> (number: Int, text: String)? {
        guard case .choices(_, let options, _)? = content, options.indices.contains(index) else { return nil }
        return (index + 1, options[index])
    }

    /// Which options get a numbered plate row: those whose button shows only a number, then 3-4.
    static func listedOptions(_ options: [String]) -> [Int] {
        var out: [Int] = []
        for i in options.indices.prefix(2) where buttonLabel(options[i], index: i) != options[i] { out.append(i) }
        out += options.indices.dropFirst(2)
        return out
    }

    /// The plate rows (shared by the lens renderer, the mirror and the height estimator).
    static func plateLines(prompt: String, options: [String], table: LensWidthTable = .current) -> [LensPlateLine] {
        let listed = listedOptions(options)
        func row(_ i: Int) -> LensPlateLine {
            let text = "\(i + 1) · \(options[i])"
            let shown = table.ellipsized(text, .meta, in: LensWidthTable.plateWidth) ?? "\(i + 1)"
            return LensPlateLine(.init(shown, .meta, .secondary))
        }
        var rows: [LensPlateLine] = []
        // Long first two options AND more options: the two option rows plus the voice hint; the
        // prompt goes (the voice asked it; the options are what the wearer must read).
        let needsHint = options.count > 2 && (listed.contains(0) || listed.contains(1))
        if needsHint {
            rows = listed.prefix(2).map(row)
            rows.append(LensPlateLine(.init(options.count > 3 ? "Say 3 or 4 for the others" : "Say 3 for the other",
                                             .meta, .secondary)))
            return rows
        }
        let shownPrompt = table.ellipsized(prompt, .body, in: LensWidthTable.plateWidth) ?? ""
        if !shownPrompt.isEmpty { rows.append(LensPlateLine(.init(shownPrompt, .body))) }
        rows += listed.prefix(maxOptionRows).map(row)
        return rows
    }
}
