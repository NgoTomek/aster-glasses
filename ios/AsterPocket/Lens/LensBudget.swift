// Lens design tokens as numbers: text budgets, type metrics, spacing, zones
// (LENS_EXPERIENCE.md §2.2-§2.4). Owner: P1.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). The DAT-typed
// tokens (`EdgeInsets`, `IconName`) are derived from these in
// Glasses/LensCardsRenderer.swift.
//
// Every pixel and characters-per-line value is a v0 proxy from the WebApps
// toolkit, NOT measured on the lens [HW H1]. When H1 recalibrates cpl, the
// `LensBudget` constants and the server schema maxLength values
// (backend ai_backend.py show_card) change in the same commit (§2.2).

import Foundation

/// Field limits, derived from characters per line (§2.2), never set independently.
enum LensBudget {
    static let title = 20          // hero / heading cpl [HW H1]
    static let line = 26           // body cpl inside a plate [HW H1]
    static let iconLine = 24       // body line with a leading icon
    static let rowLabel = 10
    static let rowValue = 12
    static let rowTotal = 22
    static let meta = 34           // meta cpl [HW H1]
    /// Button labels (STABILITY_SPEC §4.3): <= 7 characters.
    static let button = 7
    /// State words (STABILITY_SPEC §4.1): <= 9 characters.
    static let stateWord = 9
    static let card = 110          // visible characters per card (§3.4 step 5)
    static let fact = 78           // memory fact on the lens: 3 body lines (§5.8)
    static let stepDo = 40
    static let stepExpect = 26
    static let checklistNext = 20  // after "Then: "
    static let listTopic = 22
    static let workingText = 24
    static let chipTopic = 22      // "Continuing · <topic>"
    static let maxLines = 2
    static let maxRows = 3
    static let maxButtons = 2
    static let listPageSize = 3
    static let maxListItems = 7
    static let maxSteps = 12
    static let figureExpression = 40
}

/// Type and layout metrics for the height estimator (§2.2-§2.4). All [HW H1].
enum LensMetrics {
    static let canvas: Double = 600
    static let rootTop: Double = 24
    static let rootSide: Double = 24
    static let rootBottom: Double = 28
    static let plateVertical: Double = 16
    static let plateHorizontal: Double = 20
    static let gapStack: Double = 10
    static let gapLines: Double = 6
    static let gapInline: Double = 8
    static let gapRail: Double = 12
    static let lineHeightHero: Double = 48
    static let lineHeightBody: Double = 40
    static let lineHeightMeta: Double = 32
    static let iconHeight: Double = 32
    static let railHeight: Double = 80
    static let noteRowHeight: Double = 32
    /// Rail width budget before the state cluster stacks into the note row (§3.2).
    static let railMaxWidth: Double = 552
    /// Hard rule: no Aster pixel above y = 240 (zone A).
    static let hardTop: Double = 240
    /// Soft target for answer, figure, step, checklist and working cards.
    static let softTop: Double = 300
}

/// Timing tokens (§9).
enum LensTiming {
    static let thinkingHysteresis: Double = 0.4
    static let ackDelay: Double = 1.2
    static let workingCardDelay: Double = 0.7
    static let workingHandBack: Double = 10
    static let toolTimeout: Double = 55
    /// Quick search (FAST_SEARCH_AND_VISION_SPEC §5.3): terminal at 15 s, above the server's 12 s
    /// deadline, with no 10 s hand-back. Working shows from 0.7 s until the result or the timeout.
    static let quickTimeout: Double = 15
    static let minSendInterval: Double = 0.5     // <= 2 sends/s
    static let cosmeticMerge: Double = 0.3
    static let duplicateWindow: Double = 5
    static let ttlFloor: Double = 5
    static let ttlPerWord: Double = 0.35
    static let ttlBase: Double = 3
    static let ttlCap: Double = 16
    static let ttlMaxAfterSend: Double = 19      // dim may count from the send [HW H4]
    static let dimAfter: Double = 20             // [DOC L:793; HW H4]
    static let sleepAfter: Double = 25
    static let keepAlive: Double = 15            // only if H4 shows send() resets dim [HW H4]
    static let keepAlivePinnedMax: Double = 120
    static let chip: Double = 3
    static let lastCardOffer: Double = 120
    static let offerSilence: Double = 10
    static let offerSpokenYes: Double = 30
    static let pinnedStepsTTL: Double = 1800
    static let pagedListTTL: Double = 120
    static let followUpWindow: Double = 8
    static let micFrameStale: Double = 2
    static let coldStartBuffer: Double = 5
    static let displayRestartMinGap: Double = 10 // after LENS DISMISSED [HW H11]
    static let doffToEnded: Double = 120
    static let systemPauseCloseAfter: Double = 3 // only if H8 shows notifications pause the session [HW H8]
    static let otherAudioWindow: Double = 15     // window when Aster paused the wearer's audio (timed modes)
    static let checklistDoneCard: Double = 4
    static let resumedChip: Double = 3
    // Build A (package L; docs/BUILD_A_PLAN.md §5 L, STABILITY_SPEC §1-§3, BACKLOG A15/A20)
    /// A15: a content card stays until the next addressed topic, Done, or this long after its send.
    static let cardUntilTopicChange: Double = 60
    /// STABILITY_SPEC §3.3: an `expectSpeech` card falls back to its resting rail when no audio
    /// arrived this long after the send.
    static let expectSpeechTimeout: Double = 3
    /// A20: a pinch this soon after a state change acts on the previous frame's primary.
    static let pinchGrace: Double = 0.7
    /// REC note cadence on the rail-only REC frame (Patch A1: the time moves in 1 s steps; the
    /// repaint governor lets a REC-note-only change through once per `LensRepaintGovernor.recTickInterval`)
    /// [HW H4].
    static let recNoteStep: Double = 1
    /// A card or banner plate under the REC rail keeps the 5 s steps (a card is not repainted every second).
    static let recNoteStepOverCard: Double = 5
    /// STABILITY_SPEC §6.2: one `lens_metrics` line per window while a conversation is live.
    static let metricsWindow: Double = 60
    /// s1025 r3 (T6): a card whose send timed out on a started display (LensSendHealth's slow verdict) stays installed
    /// this long from its install, so its latest-wins resend can still bring it up. 25 Oct: install to recovery was
    /// 14.5 s. [M]
    static let slowCardGrace: Double = 20
}
