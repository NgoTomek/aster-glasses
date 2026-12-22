// Wave 2 capture C6 (docs/wave2/capture-design.md §2.6 with its Critique B3 and M13; Wave 2 schedule, shared
// infrastructure 6): which card on the lens waits for the wearer's decision.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests and by the macOS lens preview tool). One rule for both
// readers: LensController.decisionCardUp (so lensBusyReason says "decision": leave-now's presentProactiveCard waits, the
// machine's deliveries hold and the hands lens card age is nil) and ToolRouter's job delivery gate. A decision card is the
// machine's (an `h_` frame: its question, an OK before a send, the undo window) or a capture card that asks (Add, a pick:
// `CaptureCard.asks`). A capture card that reads or only confirms (Added, Removed, "Adds when you unlock") does not hold the
// lens. Nothing here is hardware-verified.

import Foundation

enum DecisionCards {
    /// The card `frameId` with `content` waits for his decision.
    static func isDecision(frameId: String, content: LensContent?) -> Bool {
        frameId.hasPrefix(HandsLensCopy.decisionFramePrefix) || CaptureCard.asks(content)
    }
}
