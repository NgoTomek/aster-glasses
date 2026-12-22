// PairingFlow: glasses-only pairing as a pure state machine (BIG_ROUND_PLAN §5 G task 2, D4;
// AGENTS.md "Glasses only"). Owner: G.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Driven by AppModel+Pairing.swift.
//
//   idle ─begin─▶ starting ─started─▶ codeOnLens(expiresAt) ─poll awaitingApproval─▶
//   approveOnLens(expiresAt) ─lens tap Approve/Decline (current frame id, once)─▶ approving
//   ─approve result─▶ paired | failed(code)
//
// Inputs: the start result, poll results, lens send results, lens taps (action + frame id),
// lens attach, and the clock (`now`, seconds on any monotonic-enough scale the caller keeps).
// Outputs (`Effect`): which pairing frame to show, when to clear the lens, and the one API call
// `pairApprove(approved)`, emitted exactly once per code.
//
// Rules:
// - The code is shown only on the lens. Nothing here is published or logged; `description` is
//   redacted so an accidental print never leaks it.
// - A tap is accepted only from the CURRENT approve frame id, only while `approveOnLens`, only
//   before expiry, and only once. A tap from a stale frame id (an older code, the code frame) is
//   ignored.
// - Expiry (clock or a poll with expiresIn <= 0) fails with "pairing_expired" and clears the lens.
// - A lens re-attach re-shows the current frame (code, or approve while unanswered).
// - There is no phone approve path (D4).

import Foundation

/// Which pairing frame the lens should carry.
enum PairingLensStage: String, Equatable, Sendable {
    case code, approve
}

/// What the phone may show about pairing (never the code). Mapped onto `PairingState` by AppModel.
enum PairingFlowView: Equatable, Sendable {
    case idle
    case starting
    case showingCode(expiresIn: Int, lensShown: Bool)
    /// `lensShown` false: the approve frame did not go up (the phone says so; Show code again).
    case awaitingApproval(assistant: Bool, expiresIn: Int, lensShown: Bool)
    case approving
    case paired
    case failed(code: String)
}

struct PairingFlow: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case idle
        case starting
        case codeOnLens(expiresAt: Double)
        case approveOnLens(expiresAt: Double)
        case approving
        case paired
        case failed(code: String)
    }

    /// `POST /api/pair/poll` results, without the device token.
    enum PollResult: Equatable, Sendable {
        case waiting(expiresIn: Int)
        case awaitingApproval(assistant: Bool, expiresIn: Int)
        case paired
        case rejected
    }

    /// `POST /api/pair/approve` results.
    enum ApproveResult: Equatable, Sendable {
        case paired
        case rejected
        case failed(code: String)
    }

    enum Input: Equatable, Sendable {
        /// The wearer asked for a code (the caller then calls `pairStart`).
        case begin
        case started(code: String, attempt: String, expiresIn: Int, now: Double)
        case startFailed(code: String)
        case poll(PollResult, now: Double)
        /// The poll gave up (the caller decides when: e.g. 5 transport failures in a row).
        case pollFailed(code: String)
        /// `presentSetupFrame` returned for a pairing frame.
        case lensSent(frameId: String, ok: Bool)
        case lensTap(LensAction, frameId: String, now: Double)
        case lensAttached
        case tick(now: Double)
        case approveResult(ApproveResult)
        case cancel
    }

    enum Effect: Equatable, Sendable {
        case show(PairingLensStage)
        case clearLens
        /// Call `pairApprove(secret, approved)`. Emitted at most once per code.
        case approve(Bool)
    }

    static let expiredCode = "pairing_expired"
    static let declinedCode = "declined"
    static let rejectedCode = "rejected"

    private(set) var phase: Phase = .idle
    private(set) var code: String?
    private(set) var attempt: String?
    private(set) var assistant = false
    /// Outcome of the last send of the CURRENT stage's frame; nil while none came back yet.
    private(set) var lensShown: Bool?
    /// The wearer's answer on the lens (set once per code).
    private(set) var answer: Bool?

    init() {}

    // MARK: Derived

    /// The frame stage the lens should carry now, or nil.
    var lensStage: PairingLensStage? {
        switch phase {
        case .codeOnLens: return .code
        case .approveOnLens: return answer == nil ? .approve : nil
        default: return nil
        }
    }

    /// The id of the frame the lens should carry now (nil when no pairing frame is due).
    var expectedFrameId: String? {
        guard let stage = lensStage, let attempt else { return nil }
        return PairingLensFrames.frameId(stage, attempt: attempt)
    }

    /// Starting, showing a code, waiting for the wearer, or sending the answer.
    var isInProgress: Bool {
        switch phase {
        case .starting, .codeOnLens, .approveOnLens, .approving: return true
        case .idle, .paired, .failed: return false
        }
    }

    /// The poll loop should keep running.
    var isPolling: Bool {
        switch phase {
        case .codeOnLens, .approveOnLens: return true
        default: return false
        }
    }

    func view(now: Double) -> PairingFlowView {
        switch phase {
        case .idle: return .idle
        case .starting: return .starting
        case .codeOnLens(let at):
            // Until the first send result comes back the phone says "starting", never "the lens
            // didn't show it".
            guard let shown = lensShown else { return .starting }
            return .showingCode(expiresIn: Self.remaining(at, now), lensShown: shown)
        case .approveOnLens(let at):
            return .awaitingApproval(assistant: assistant, expiresIn: Self.remaining(at, now), lensShown: lensShown ?? true)
        case .approving: return .approving
        case .paired: return .paired
        case .failed(let code): return .failed(code: code)
        }
    }

    static func remaining(_ expiresAt: Double, _ now: Double) -> Int {
        max(0, Int((expiresAt - now).rounded(.up)))
    }

    // MARK: Transitions

    mutating func handle(_ input: Input) -> [Effect] {
        switch input {
        case .begin:
            guard !isInProgress else { return [] }
            self = PairingFlow()
            phase = .starting
            return []

        case .started(let code, let attempt, let expiresIn, let now):
            guard phase == .starting else { return [] }   // cancelled meanwhile
            self.code = code
            self.attempt = attempt
            guard expiresIn > 0 else { return fail(Self.expiredCode) }
            phase = .codeOnLens(expiresAt: now + Double(expiresIn))
            lensShown = nil
            return [.show(.code)]

        case .startFailed(let code):
            guard phase == .starting else { return [] }
            return fail(code)

        case .poll(let result, let now):
            return handlePoll(result, now: now)

        case .pollFailed(let code):
            guard isPolling else { return [] }
            return fail(code)

        case .lensSent(let frameId, let ok):
            guard frameId == expectedFrameId else { return [] }
            lensShown = ok
            return []

        case .lensTap(let action, let frameId, let now):
            guard case .approveOnLens(let at) = phase, answer == nil,
                  let attempt, frameId == PairingLensFrames.approveFrameId(attempt: attempt),
                  action == .approve || action == .decline else { return [] }
            guard now < at else { return fail(Self.expiredCode) }
            let approved = action == .approve
            answer = approved
            phase = .approving
            return [.approve(approved)]

        case .lensAttached:
            guard let stage = lensStage else { return [] }
            return [.show(stage)]

        case .tick(let now):
            switch phase {
            case .codeOnLens(let at), .approveOnLens(let at):
                return now >= at ? fail(Self.expiredCode) : []
            default:
                return []
            }

        case .approveResult(let result):
            guard phase == .approving else { return [] }
            switch result {
            case .paired:
                return finish(.paired)
            case .rejected:
                return fail(answer == false ? Self.declinedCode : Self.rejectedCode)
            case .failed(let code):
                return fail(code)
            }

        case .cancel:
            let hadLens = phase != .idle
            self = PairingFlow()
            return hadLens ? [.clearLens] : []
        }
    }

    private mutating func handlePoll(_ result: PollResult, now: Double) -> [Effect] {
        switch (phase, result) {
        case (.codeOnLens, .waiting(let e)):
            guard e > 0 else { return fail(Self.expiredCode) }
            phase = .codeOnLens(expiresAt: now + Double(e))
            return []
        case (.approveOnLens, .waiting(let e)):
            // The server does not go back from claimed; keep the approve frame, honour expiry.
            return e > 0 ? [] : fail(Self.expiredCode)
        case (.codeOnLens, .awaitingApproval(let a, let e)):
            assistant = a
            guard e > 0 else { return fail(Self.expiredCode) }
            phase = .approveOnLens(expiresAt: now + Double(e))
            lensShown = nil
            answer = nil
            return [.show(.approve)]
        case (.approveOnLens, .awaitingApproval(let a, let e)):
            assistant = a
            guard e > 0 else { return fail(Self.expiredCode) }
            phase = .approveOnLens(expiresAt: now + Double(e))
            return []
        case (.codeOnLens, .paired), (.approveOnLens, .paired), (.approving, .paired):
            // Completed already (e.g. a lost approve response): the token is stored by the poll.
            return finish(.paired)
        case (.codeOnLens, .rejected), (.approveOnLens, .rejected), (.approving, .rejected):
            return fail(answer == false ? Self.declinedCode : Self.rejectedCode)
        default:
            return []
        }
    }

    private mutating func fail(_ code: String) -> [Effect] { finish(.failed(code: code)) }

    /// Terminal: forget the code and clear the lens.
    private mutating func finish(_ terminal: Phase) -> [Effect] {
        phase = terminal
        code = nil
        lensShown = nil
        return [.clearLens]
    }

    // MARK: Phone copy for failures (never the code; U's PairingCopy may override per code)

    static func failureMessage(code: String) -> String {
        switch code {
        case expiredCode: return "That code expired. Tap Show a new code and look at your glasses again."
        case declinedCode: return "You chose Decline on your glasses. Show a new code to try again."
        case rejectedCode: return "Pairing was turned down. Show a new code to try again."
        case "keychain": return "Paired, but this phone couldn't save it. Show a new code to try again."
        case "transport", "timeout": return "You're offline. Pairing needs the internet on this phone."
        case "pair_again": return "This phone needs to be paired again (with assistant access)."
        default: return "Pairing didn't finish. Show a new code to try again."
        }
    }
}

extension PairingFlow: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Redacted: the code never appears in a print, a log or a test failure message.
    var description: String { "PairingFlow(\(Self.redacted(phase)), attempt: \(attempt ?? "-"), lensShown: \(String(describing: lensShown)))" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["phase": Self.redacted(phase)], displayStyle: .struct) }

    private static func redacted(_ phase: Phase) -> String {
        switch phase {
        case .idle: return "idle"
        case .starting: return "starting"
        case .codeOnLens: return "codeOnLens"
        case .approveOnLens: return "approveOnLens"
        case .approving: return "approving"
        case .paired: return "paired"
        case .failed(let code): return "failed(\(code))"
        }
    }
}

// MARK: Review fixes (big round)

extension PairingFlow {
    /// The approve request failed in a way that does not prove the server never saw it (no reply,
    /// a timeout, a gateway 5xx). The server keeps a "paired" receipt for 60 s, so the phone asks
    /// `/api/pair/poll` before failing; only a definite server answer fails at once.
    static func approveMayHaveLanded(status: Int, code: String) -> Bool {
        if status == 0 { return code != "cancelled" }
        return (500...599).contains(status)
    }

    /// Receipt lookups after such a failure: `approveRecoveryDelays.count` polls, well inside the
    /// server's 60 s receipt lifetime.
    static let approveRecoveryDelays: [Double] = [1, 3, 6]
}

/// The name this phone gives its device in the web companion's device list (the server accepts
/// plain text, 1-40 characters). "iPhone · 1 Oct": the phone model name and the pairing date, so
/// two pairings of the same phone can be told apart. Never the code, never a personal name
/// beyond what iOS reports (iOS 16+ reports only the model, "iPhone").
enum PairingDeviceName {
    static let maxCharacters = 40

    static func make(phoneName: String, pairedOn date: Date, calendar: Calendar = .current) -> String {
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let parts = calendar.dateComponents([.day, .month], from: date)
        let day = parts.day.map(String.init) ?? ""
        let month = parts.month.flatMap { (1...12).contains($0) ? months[$0 - 1] : nil } ?? ""
        let base = sanitize(phoneName) ?? "iPhone"
        let suffix = day.isEmpty || month.isEmpty ? "" : " · \(day) \(month)"
        let head = String(base.prefix(maxCharacters - suffix.count)).trimmingCharacters(in: .whitespaces)
        return head + suffix
    }

    /// Plain text: control and format characters dropped, whitespace collapsed, at most 40
    /// characters. nil when nothing is left.
    static func sanitize(_ value: String) -> String? {
        let kept = value.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: return false
            default: return true
            }
        }
        let text = String(String.UnicodeScalarView(kept)).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let cut = String(text.prefix(maxCharacters)).trimmingCharacters(in: .whitespaces)
        return cut.isEmpty ? nil : cut
    }
}
