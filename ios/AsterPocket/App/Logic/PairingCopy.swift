// Pairing copy for the phone (UI_SPEC §6.5; BIG_ROUND_PLAN D4, D5). Owner: U.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
// Glasses only: the code is shown ONLY on the lens. The phone says "Look at your glasses", names
// the web page (`AppModel.companionURL`, never a hard-coded host in copy) and never shows, logs or
// takes the code. Approval is a pinch on Approve on the lens; the phone has no Approve button.
// A pairing is kept until it is revoked or unused for 30 days (D5): the phone shows "Paired
// since …" and claims no expiry. No sentence here says "account", "companion", "claimed",
// "token" or "assistant access".

import Foundation

/// Pairing as Step 5 and Home see it. Mapped from `PairingState` (AppModel) by the app, so this
/// file stays pure. It never carries the code.
enum PairingPhase: Equatable, Sendable {
    /// Nothing started yet.
    case idle
    /// Asking the server for a code.
    case starting
    /// The code is on the lens; the owner types it on the web page.
    case codeOnLens(expiresIn: Int)
    /// The lens did not show the code (`presentSetupFrame` false, or no lens attached).
    case lensMissed(expiresIn: Int)
    /// The code was typed on the web page: the wearer pinches Approve on the lens.
    case entered(expiresIn: Int)
    /// The code was typed, but the lens did not show Approve · Decline (G: `pairingLensShown`).
    case approveMissed(expiresIn: Int)
    case approving
    case paired(since: Date)
    case expired
    /// Declined on the glasses.
    case declined
    /// No connection while pairing.
    case offline
    /// The server ended this phone's pairing (revoked, or 30 days unused): pair again.
    case pairAgain
    case failed

    /// Maps a failure code from the pairing flow (owner G) onto a phase.
    static func failure(code: String) -> PairingPhase {
        let c = code.lowercased()
        if c.contains("expired") { return .expired }
        if c == "rejected" || c == "declined" { return .declined }
        if c == "transport" || c == "timeout" || c == "offline" { return .offline }
        if c == "pair_again" || c == "device_disconnected" { return .pairAgain }
        return .failed
    }
}

/// The Step 5 page (UI_SPEC §6.5), derived from the phase.
struct PairingPage: Equatable, Sendable {
    /// The large line ("Look at your glasses").
    let state: String
    /// The three numbered lines, only while a code is (or should be) on the lens.
    let steps: [String]
    /// The web page's host, shown under step 1 with Copy link (nil when the steps are hidden).
    let host: String?
    /// A waiting line with the dot ("Waiting for your glasses…"), nil when not waiting.
    let waiting: String?
    /// A meta line under the waiting line ("The code changes in 0:48").
    let meta: String?
    /// A problem or result line, with its tone.
    let message: String?
    let messageTone: HomeTone
    let primary: SetupAction?
    let text: SetupAction?
    /// The page is finished (paired): setup moves to Done.
    let finished: Bool
}

enum PairingCopy {
    /// "4:47" for a countdown in seconds (never negative; minutes are not padded).
    static func countdown(_ seconds: Int) -> String {
        let s = max(0, seconds)
        return "\(s / 60):" + String(format: "%02d", s % 60)
    }

    /// "The code changes in 0:48".
    static func codeChanges(_ seconds: Int) -> String { "The code changes in \(countdown(seconds))" }

    /// The web companion: shown in pairing copy, on the
    /// lens code frame, and opened / copied by Setup step 5 (via `AppModel.companionURL`). Lives here,
    /// in pure logic, so the hostless unit tests pin it.
    static let companionURL = URL(string: "https://aster.example/")!

    /// The web page's host for display ("aster.example").
    static func host(_ url: URL) -> String { url.host ?? url.absoluteString }

    static let lookAtGlasses = "Look at your glasses"

    /// The three numbered steps (UI_SPEC §6.5). The host is shown under step 1 (`UrlChip`).
    /// Approve is pinched on the lens (D4; the copy gate "Pinch Approve" is met by package G's
    /// lens approval).
    static let steps: [String] = [
        "A 6-digit code is on your lens. Open this page on any phone or computer:",
        "Type the code there.",
        "Pinch Approve on your glasses.",
    ]

    static let entered = "Code accepted. Now pinch Approve on your glasses."
    static let lensMissed = "Your lens didn't show the code. Make sure your glasses are on and awake."
    static let approveMissed = "Code accepted, but your lens didn't show Approve. Make sure your glasses are on and awake."
    static let expired = "That code expired. Tap Show a new code and look at your glasses again."
    static let declined = "Not approved on your glasses. Show a new code to try again."
    static let offline = "You're offline. Pairing needs the internet on this phone."
    static let pairAgain = "This phone's pairing ended. Show a new code on your glasses to pair again."
    static let failed = "Pairing didn't finish. Show a new code to try again."
    static let noExpiryKnown = "Codes last about a minute."

    /// The Can't see a code? sheet.
    static let cantSeeTitle = "Can't see a code?"
    static let cantSeeBody = "Wake the glasses with a tap and look straight ahead. The code sits low on the lens. If the lens stays blank, the glasses may need an update in Meta AI."

    /// "Paired since 1 Oct, 09:12" (D5: no expiry is claimed).
    static func pairedSince(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        "Paired since \(shortDateTime(date, locale: locale, timeZone: timeZone))"
    }

    static func shortDateTime(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = locale
        f.timeZone = timeZone
        f.setLocalizedDateFormatFromTemplate("d MMM jj:mm")
        return f.string(from: date)
    }

    /// Settings' and Home's line when there is no pairing.
    static let notPaired = "Not paired. Pair on your glasses to start."
    /// The rolling expiry, said once in Settings (D5).
    static let keptUntil = "Stays paired until you forget it, or after 30 days without use."

    /// Step 5 from the phase. `host` comes from `AppModel.companionURL`.
    static func page(_ phase: PairingPhase, host: String) -> PairingPage {
        let s = steps
        func page(steps: [String] = [], waiting: String? = nil, meta: String? = nil, message: String? = nil,
                  tone: HomeTone = .normal, primary: SetupAction?, text: SetupAction?, finished: Bool = false) -> PairingPage {
            PairingPage(state: lookAtGlasses, steps: steps, host: steps.isEmpty ? nil : host, waiting: waiting, meta: meta,
                        message: message, messageTone: tone, primary: primary, text: text, finished: finished)
        }
        switch phase {
        case .idle:
            return page(steps: s, primary: .showCode, text: .cantSeeCode)
        case .starting:
            return page(steps: s, waiting: "Asking your glasses to show a code\u{2026}", primary: .openWebPage, text: .cantSeeCode)
        case .codeOnLens(let expiresIn):
            return page(steps: s, waiting: "Waiting for your glasses\u{2026}",
                        meta: expiresIn > 0 ? codeChanges(expiresIn) : noExpiryKnown,
                        primary: .openWebPage, text: .cantSeeCode)
        case .lensMissed:
            return page(steps: s, message: lensMissed, tone: .degraded, primary: .showCodeAgain, text: .cantSeeCode)
        case .entered(let expiresIn):
            return page(waiting: "Waiting for your glasses\u{2026}",
                        meta: expiresIn > 0 ? codeChanges(expiresIn) : nil, message: entered,
                        primary: nil, text: .showNewCode)
        case .approveMissed:
            return page(message: approveMissed, tone: .degraded, primary: .showCodeAgain, text: .showNewCode)
        case .approving:
            return page(waiting: "Finishing\u{2026}", primary: nil, text: nil)
        case .paired:
            return page(message: "Paired.", primary: .continueOn, text: nil, finished: true)
        case .expired:
            return page(message: expired, tone: .degraded, primary: .showNewCode, text: .cantSeeCode)
        case .declined:
            return page(message: declined, tone: .degraded, primary: .showNewCode, text: nil)
        case .offline:
            return page(message: offline, tone: .degraded, primary: .showNewCode, text: nil)
        case .pairAgain:
            return page(steps: s, message: pairAgain, tone: .degraded, primary: .showNewCode, text: .cantSeeCode)
        case .failed:
            return page(message: failed, tone: .failed, primary: .showNewCode, text: .cantSeeCode)
        }
    }
}
