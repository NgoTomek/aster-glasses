// Pairing frames for the lens (BIG_ROUND_PLAN §5 G task 3, D4; AGENTS.md "Glasses only").
// Owner: G.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// Two setup frames, sent outside any conversation through `LensController.presentSetupFrame`:
//   code frame     content `.pairingCode(code)`,           note = the web page host (globe),
//                  no rail, no buttons.
//   approve frame  content `.pairingApprove(code: code)`,  no note, no rail,
//                  buttons Approve · Decline (drawn by V's LensCardsRenderer.lowerRows).
//
// Frame ids. BIG_ROUND_PLAN §5 G named the ids `pairing:<code>` / `pairing:approve:<code>`.
// DEVIATION (G, 1 Oct): the ids carry an opaque per-attempt token instead of the code, because
// frame ids are logged (`card_sent.frame_id`, `lens_action.frame_id`, `lens_self_test.frame_id`)
// and the code must never reach a log or the phone. Ids are `pairing:code:<attempt>` and
// `pairing:approve:<attempt>`; the prefix is still `pairing:` (`AppModel.pairingFrameIdPrefix`).
//
// Wording handed to V (V wires these into `LensPlateLayout.lines(for:)` and the matching
// `HeightEstimator` rows; G never edits those files):
//   .pairingCode(code):     [meta, secondary] Copy.codeHeader       "Pair Aster"
//                           [heading]         code                   "482913"
//                           [body, secondary] Copy.codeHint         "Type it on the web page"
//   .pairingApprove(code):  [meta, secondary] Copy.approveHeader    "Approve pairing?"
//                           [heading]         code
//                           [body, secondary] Copy.approveHint      "Same code on the web page?"
// Legibility, reach of Approve with one pinch and clearing after approval are NOT tested on
// glasses (BIG_ROUND_PLAN §8 hardware tests).

import Foundation

enum PairingLensFrames {
    /// Same value as `AppModel.pairingFrameIdPrefix` (kept here so the pure layer can test ids).
    static let idPrefix = "pairing:"

    enum Copy {
        static let codeHeader = "Pair Aster"
        static let codeHint = "Type it on the web page"
        static let approveHeader = "Approve pairing?"
        static let approveHint = "Same code on the web page?"
        /// Note when the host is too long for one meta line (never a cut host).
        static let hostTooLong = "Use the link in the Aster app"
    }

    static func codeFrameId(attempt: String) -> String { idPrefix + "code:" + attempt }
    static func approveFrameId(attempt: String) -> String { idPrefix + "approve:" + attempt }

    static func frameId(_ stage: PairingLensStage, attempt: String) -> String {
        switch stage {
        case .code: return codeFrameId(attempt: attempt)
        case .approve: return approveFrameId(attempt: attempt)
        }
    }

    /// True for any pairing frame id (current or stale).
    static func isPairingFrameId(_ id: String) -> Bool { id.hasPrefix(idPrefix) }

    /// The host the wearer types the code at, as one meta line (<= LensBudget.meta). The host
    /// comes from the caller (`AppModel.companionURL`), never from a constant here.
    static func hostNote(_ host: String) -> LensNote {
        var h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if h.hasPrefix("www.") { h.removeFirst(4) }
        let text = (h.isEmpty || h.count > LensBudget.meta) ? Copy.hostTooLong : h
        return LensNote(nil, text, channel: .info)   // Patch M2 review (V5): no globe on the lens
    }

    /// The code frame: the code, where to type it.
    static func codeFrame(code: String, host: String, attempt: String) -> LensFrame {
        LensFrame(id: codeFrameId(attempt: attempt), cls: .content, content: .pairingCode(code),
                  note: hostNote(host), rail: nil)
    }

    /// The approve frame: the same code again and Approve · Decline.
    static func approveFrame(code: String, attempt: String) -> LensFrame {
        LensFrame(id: approveFrameId(attempt: attempt), cls: .content, content: .pairingApprove(code: code),
                  note: nil, rail: nil)
    }

    static func frame(_ stage: PairingLensStage, code: String, host: String, attempt: String) -> LensFrame {
        switch stage {
        case .code: return codeFrame(code: code, host: host, attempt: attempt)
        case .approve: return approveFrame(code: code, attempt: attempt)
        }
    }

    /// A fresh opaque attempt token (8 lowercase hex characters). Never derived from the code.
    static func newAttempt() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    }
}
