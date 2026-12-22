// Setup checklist model (LENS_EXPERIENCE.md §11.2): one live row at a time, one fix per
// row, each row checked against evidence ("sent" never passes a row, PM 2 / PM 28).
// Owner: P5.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Times are seconds on a
// monotonic clock supplied by the caller (ProbeClock in the app, plain numbers in tests).
//
// Order deviation from the §11.2 mock (reported in the P5 hand-off): "Allow Aster in Meta AI"
// comes before "Glasses connected", because the DAT SDK reports devices to an app only after
// registration [INF], and a "Pair with Aster" row is added before the microphone, because
// voice needs the device token from pairing.
// Big round (UI_SPEC §6.1-§6.6, owner U): first run is now the 5-step `SetupFlow` below
// (Meta AI ▸ Allow ▸ Connect ▸ Glasses audio ▸ Look at your glasses ▸ Done). The checklist rows
// stay as the evidence model (Home's readiness, Settings › Help › Try it out, Diagnostics).
// Glasses only: there is no phone-mic path, and pairing needs the lens (the code is on it).
// Three tracks, each with at most one live row (fix round 2, 2026-10-01):
// - voice (Look at your glasses, Allow the microphone, Know what Aster can't do). "Know what
//   Aster can't do" is the §10.2 rule 7 bystander
//   statement, so it is on the required path; allowing the microphone from setup (or from Now's
//   "Good to know" sheet) records it as read in the same tap.
// - glasses (Meta AI, Allow, Connect, then Test the lens): the lens test needs the glasses.
// - tries (Test your voice, Try stopping Aster, Nearby answers): need only the voice track, so a
//   voice-only owner can run them while the glasses rows are still open.
//
// Every timeout is a design estimate [INF], not a measured hardware time.
//
// Display (simulator critique round, 2026-10-01): the
// screen shows the REQUIRED path first. "Talk to Aster" (pair, microphone) comes first because
// voice needs nothing else; "Glasses" groups the three Meta AI / glasses rows; the five
// self-tests sit in a collapsed "Try it out (optional)" group. `rows` keeps the
// `SetupStep.allCases` order; grouping, numbering and copy are display only.

import Foundation

enum SetupStep: String, CaseIterable, Codable, Sendable {
    case metaAIInstalled, allowInMetaAI, glassesConnected, pairAster, microphone
    case testLens, testVoice, testStopping, whatAsterCantDo, nearbyAnswers

    var title: String {
        switch self {
        // Imperative titles: each says what to do, so a filled marker never reads as "done".
        case .metaAIInstalled: return "Install the Meta AI app"
        case .allowInMetaAI: return "Allow Aster in Meta AI"
        case .glassesConnected: return "Connect your glasses"
        case .pairAster: return "Look at your glasses"
        case .microphone: return "Allow the microphone"
        case .testLens: return "Test the lens"
        case .testVoice: return "Test your voice"
        case .testStopping: return "Try stopping Aster"
        case .whatAsterCantDo: return "Know what Aster can't do"
        case .nearbyAnswers: return "Turn on nearby answers"
        }
    }

    /// One sentence shown under the live row: what to do now.
    var instruction: String {
        switch self {
        case .metaAIInstalled: return "Aster reaches your glasses through the Meta AI app."
        case .allowInMetaAI: return "Meta AI asks once whether Aster may use your glasses."
        case .glassesConnected: return "Put the glasses on, unfolded and near this phone."
        case .pairAster: return "A code shows on your lens. Type it on Aster's web page, then pinch Approve on your glasses."
        case .microphone: return "Aster hears you through your glasses only after you start a conversation."
        case .testLens: return "A test card goes to your lens. Pinch \u{201C}I see it\u{201D} when you can read it."
        case .testVoice: return "Say: \u{201C}Aster, what time is it?\u{201D}"
        case .testStopping: return "Ask something long. While Aster talks, pinch Stop (or tap Stop here)."
        case .whatAsterCantDo: return "A few things to know before you use Aster around people."
        case .nearbyAnswers: return "Lets Aster answer \u{201C}near here\u{201D} questions with your city name only."
        }
    }

    /// The one fix button of the live row (nil = the row has its own controls).
    var fixTitle: String? {
        switch self {
        case .metaAIInstalled: return "Get Meta AI"
        case .allowInMetaAI: return "Open Meta AI"
        case .glassesConnected: return "Connect glasses"
        case .pairAster: return nil
        case .microphone: return "Allow microphone"
        case .testLens: return "Send test card"
        case .testVoice: return "Start voice test"
        case .testStopping: return "Start stop test"
        case .whatAsterCantDo: return "Got it"
        case .nearbyAnswers: return "Allow"
        }
    }

    /// The display group (required voice path, glasses, optional tries).
    var group: SetupGroup {
        switch self {
        case .pairAster, .microphone, .whatAsterCantDo: return .voice
        case .metaAIInstalled, .allowInMetaAI, .glassesConnected: return .glasses
        case .testLens, .testVoice, .testStopping, .nearbyAnswers: return .tryItOut
        }
    }

    /// Skippable rows stay amber until they pass (§11.2: the lens test is skippable; voice
    /// never depends on it). Nearby answers is optional.
    var skippable: Bool { self == .testLens || self == .nearbyAnswers }

    /// Seconds an attempt may run before the row shows its exact advice [INF].
    var timeoutSeconds: Double? {
        switch self {
        case .allowInMetaAI: return 90
        case .glassesConnected: return 30
        case .testLens: return 30
        case .testVoice: return 45
        case .testStopping: return 60
        case .metaAIInstalled, .pairAster, .microphone, .whatAsterCantDo, .nearbyAnswers: return nil
        }
    }

    /// Exact advice when an attempt timed out ("fact. way out.").
    var timeoutAdvice: String {
        switch self {
        case .allowInMetaAI, .glassesConnected:
            return "Open Meta AI for a second, then come back."
        case .testLens:
            return "Nothing came back from the lens. Wake the glasses and try again, or skip: voice works without it."
        case .testVoice:
            return "Aster didn't answer. Check this phone has signal, then try again."
        case .testStopping:
            return "No stop was measured. Ask something long, then pinch Stop while Aster is talking."
        case .metaAIInstalled, .pairAster, .microphone, .whatAsterCantDo, .nearbyAnswers:
            return "Try again."
        }
    }
}

/// How the checklist is shown: the required path first, then the optional tries.
enum SetupGroup: String, CaseIterable, Sendable {
    case voice, glasses, tryItOut

    var title: String {
        switch self {
        case .voice: return "Talk to Aster"
        case .glasses: return "Glasses"
        case .tryItOut: return "Try it out (optional)"
        }
    }

    /// One line under the group header: why it is there.
    var subtitle: String {
        switch self {
        case .voice: return "Pairing shows a code on your lens. Aster hears you through your glasses."
        case .glasses: return "Aster talks to you through your glasses."
        case .tryItOut: return "Short checks you can run once voice works, or any time from Settings. The lens test needs your glasses."
        }
    }

    var isRequired: Bool { self != .tryItOut }

    /// Steps of the group, in checklist order.
    var steps: [SetupStep] { SetupStep.allCases.filter { $0.group == self } }
}

/// The button at the bottom of the first-run screen.
enum SetupExit: Equatable, Sendable {
    /// Every required step is done.
    case done
    /// Voice works; the glasses rows are still open.
    case voiceOnly
    /// Voice is not ready yet.
    case later

    var title: String {
        switch self {
        case .done: return "Start using Aster"
        case .voiceOnly: return "Use voice now, glasses later"
        case .later: return "Finish later"
        }
    }

    /// The done exit is the screen's one primary action; the others are quiet.
    var isPrimary: Bool { self == .done }
}

enum SetupRowStatus: Equatable, Sendable {
    case pending
    case active
    /// An attempt is running (test card sent, waiting for the pinch, ...).
    case checking
    case passed(detail: String?)
    /// Red with the exact fix ("Update your glasses in Meta AI").
    case failed(fix: String)
    /// Skipped (amber) until it passes.
    case skipped
    /// Timed out with exact advice ("Open Meta AI for a second, then come back.").
    case timedOut(advice: String)

    /// Passed or skipped: the checklist can move past this row.
    var isSettled: Bool {
        switch self {
        case .passed, .skipped: return true
        default: return false
        }
    }
}

/// An attempt the wearer started from the live row's fix button.
struct SetupAttempt: Equatable, Sendable {
    let step: SetupStep
    let startedAt: Double
    /// The attempt failed at once with this exact fix (no waiting for the timeout).
    var failure: String? = nil
}

/// Evidence the app has gathered; the checklist derives every row from it.
struct SetupEvidence: Equatable, Sendable {
    /// The DAT SDK can see the Meta AI app (registration state is not `.unavailable`) [INF].
    var metaAIInstalled = false
    /// Operator-entered Meta AI version, shown on the row when known.
    var metaAIVersion: String?
    var registered = false
    var glassesConnected = false
    /// `Compatibility.deviceUpdateRequired / .sdkUpdateRequired` or an on-glasses app update: the exact fix.
    var compatibilityFix: String?
    var paired = false
    var micGranted = false
    var micDenied = false
    /// The nonce card's onClick arrived (never just "sent").
    var lensNonceConfirmed = false
    var lensSkipped = false
    /// Aster answered out loud (player evidence) after the wearer spoke.
    var voiceHeard = false
    var voiceLatencyMs: Double?
    /// Stop pinch → player queue drained, from the audio evidence clock.
    var stopSilenceMs: Double?
    var cantDoAcknowledged = false
    var locationDecided = false
    var locationAllowed = false
    /// The running attempt, if any, and the clock now (for timeouts).
    var attempt: SetupAttempt?
    var now: Double = 0
}

enum SetupChecklist {
    /// Target silence after a Stop pinch (G3 pass line) [HW H6].
    static let stopTargetMs: Double = 150

    /// Row statuses in `SetupStep.allCases` order. Each track (voice, glasses, tries) has at most
    /// one live row (`.active`, `.checking`, `.failed` or `.timedOut`): its first row that is
    /// neither passed nor skipped. Every later unsettled row of that track is `.pending`, and the
    /// tries stay `.pending` until the voice track is settled.
    static func rows(_ e: SetupEvidence) -> [(SetupStep, SetupRowStatus)] {
        var live: Set<SetupTrack> = []
        let voiceSettled = voiceTrack.allSatisfy { passDetail($0, e) != nil || isSkipped($0, e) }
        return SetupStep.allCases.map { step in
            if let detail = passDetail(step, e) { return (step, .passed(detail: detail.isEmpty ? nil : detail)) }
            if isSkipped(step, e) { return (step, .skipped) }
            let t = track(of: step)
            guard !live.contains(t), t != .tries || voiceSettled else { return (step, .pending) }
            live.insert(t)
            return (step, liveStatus(step, e))
        }
    }

    /// The live-row tracks (see the file header).
    enum SetupTrack: Hashable, Sendable { case voice, glasses, tries }

    static func track(of step: SetupStep) -> SetupTrack {
        if voiceTrack.contains(step) { return .voice }
        if triesTrack.contains(step) { return .tries }
        return .glasses
    }

    /// Rows that only voice needs: live even while glasses rows are open.
    static let voiceTrack: [SetupStep] = [.pairAster, .microphone, .whatAsterCantDo]
    /// Tries that need voice, not glasses: live once the voice track is settled.
    static let triesTrack: [SetupStep] = [.testVoice, .testStopping, .nearbyAnswers]

    /// The live row's button title, named after what it does (§11.2: one exact fix button).
    static func buttonTitle(step: SetupStep, status: SetupRowStatus, needsFirmwareUpdate: Bool,
                            needsAppUpdate: Bool, micDenied: Bool) -> String? {
        guard let fix = step.fixTitle else { return nil }
        if status == .checking { return step == .testLens ? "Send again" : nil }
        if step == .glassesConnected {
            if needsFirmwareUpdate || needsAppUpdate { return "Update in Meta AI" }
        }
        if step == .microphone, micDenied { return "Open Settings" }
        switch status {
        case .timedOut, .failed: return "Try again"
        default: return fix
        }
    }

    /// Passed or skipped rows over all rows.
    static func progress(_ rows: [(SetupStep, SetupRowStatus)]) -> (done: Int, total: Int) {
        (rows.filter { $0.1.isSettled }.count, rows.count)
    }

    /// Every row passed or skipped.
    static func isComplete(_ rows: [(SetupStep, SetupRowStatus)]) -> Bool { rows.allSatisfy { $0.1.isSettled } }

    /// The live row, if setup is not complete.
    static func liveStep(_ rows: [(SetupStep, SetupRowStatus)]) -> SetupStep? { rows.first { !$0.1.isSettled }?.0 }

    /// Voice can be used once pairing and the microphone are settled; the lens test never blocks it (§11.6).
    static func voiceReady(_ e: SetupEvidence) -> Bool { e.paired && e.micGranted }

    // MARK: Display (required path first)

    /// Groups in display order (voice, glasses, try it out), each with its rows in checklist order.
    static func groups(_ rows: [(SetupStep, SetupRowStatus)]) -> [(group: SetupGroup, rows: [(SetupStep, SetupRowStatus)])] {
        SetupGroup.allCases.map { g in (g, rows.filter { $0.0.group == g }) }
    }

    /// Required steps in display order: the numbers the owner sees (1 Pair this phone ... 6 Connect your glasses).
    static let requiredSteps: [SetupStep] = SetupGroup.allCases.filter(\.isRequired).flatMap(\.steps)

    /// The step's number on screen (required steps only; optional tries are not numbered).
    static func number(of step: SetupStep) -> Int? {
        requiredSteps.firstIndex(of: step).map { $0 + 1 }
    }

    /// Settled required rows over all required rows.
    static func requiredProgress(_ rows: [(SetupStep, SetupRowStatus)]) -> (done: Int, total: Int) {
        let required = rows.filter { $0.0.group.isRequired }
        return (required.filter { $0.1.isSettled }.count, required.count)
    }

    static func requiredComplete(_ rows: [(SetupStep, SetupRowStatus)]) -> Bool {
        let p = requiredProgress(rows)
        return p.done == p.total
    }

    /// The visible progress caption beside the bar.
    static func progressLabel(_ rows: [(SetupStep, SetupRowStatus)]) -> String {
        let p = requiredProgress(rows)
        if p.done == p.total { return "All \(p.total) steps done" }
        return "\(p.done) of \(p.total) done"
    }

    /// The live row that gets the screen's one filled button: the first live row in display order.
    static func primaryLiveStep(_ rows: [(SetupStep, SetupRowStatus)]) -> SetupStep? {
        groups(rows).flatMap { $0.rows }.first { isLive($0.1) }?.0
    }

    static func isLive(_ s: SetupRowStatus) -> Bool {
        switch s {
        case .active, .checking, .failed, .timedOut: return true
        default: return false
        }
    }

    /// The first-run screen's exit button.
    static func exit(_ rows: [(SetupStep, SetupRowStatus)], voiceReady: Bool) -> SetupExit {
        if requiredComplete(rows) { return .done }
        return voiceReady ? .voiceOnly : .later
    }

    // MARK: Internals

    /// nil = not passed; "" = passed without detail.
    private static func passDetail(_ step: SetupStep, _ e: SetupEvidence) -> String? {
        switch step {
        case .metaAIInstalled:
            guard e.metaAIInstalled else { return nil }
            return e.metaAIVersion.map { $0.isEmpty ? "" : "v\($0)" } ?? ""
        case .allowInMetaAI:
            return e.registered ? "" : nil
        case .glassesConnected:
            return e.glassesConnected && e.compatibilityFix == nil ? "" : nil
        case .pairAster:
            return e.paired ? "" : nil
        case .microphone:
            return e.micGranted ? "" : nil
        case .testLens:
            return e.lensNonceConfirmed ? "Confirmed on your lens" : nil
        case .testVoice:
            guard e.voiceHeard else { return nil }
            if let ms = e.voiceLatencyMs { return "Heard · answered in \(seconds(ms))" }
            return "Heard"
        case .testStopping:
            // Plain words here; the measured milliseconds are in Diagnostics.
            guard let ms = e.stopSilenceMs else { return nil }
            return ms <= stopTargetMs ? "Stopped quickly" : "Stopped, but slower than it should be"
        case .whatAsterCantDo:
            return e.cantDoAcknowledged ? "" : nil
        case .nearbyAnswers:
            return e.locationDecided && e.locationAllowed ? "City only" : nil
        }
    }

    private static func isSkipped(_ step: SetupStep, _ e: SetupEvidence) -> Bool {
        switch step {
        case .testLens: return e.lensSkipped
        case .nearbyAnswers: return e.locationDecided && !e.locationAllowed
        default: return false
        }
    }

    private static func liveStatus(_ step: SetupStep, _ e: SetupEvidence) -> SetupRowStatus {
        if step == .glassesConnected, let fix = e.compatibilityFix { return .failed(fix: fix) }
        if step == .microphone && e.micDenied { return .failed(fix: "Allow the microphone for Aster in iOS Settings.") }
        guard let attempt = e.attempt, attempt.step == step else { return .active }
        if let failure = attempt.failure { return .failed(fix: failure) }
        if let limit = step.timeoutSeconds, e.now - attempt.startedAt >= limit {
            return .timedOut(advice: step.timeoutAdvice)
        }
        return .checking
    }

    private static func seconds(_ ms: Double) -> String {
        String(format: "%.1f s", ms / 1000)
    }
}

// MARK: - First run: 5 steps + Done (UI_SPEC §6.1-§6.6, big round; owner U)

/// Every action a setup page offers. The screen maps each to one call; the titles are here so
/// the words are tested.
enum SetupAction: String, Equatable, Sendable, CaseIterable {
    case getMetaAI, continueOn, openMetaAIToAllow, whyNeeded, whatHappened, connectGlasses, updateInMetaAI
    case allowMicrophone, openSettings, openWebPage, copyLink, showCode, showNewCode, showCodeAgain, cantSeeCode
    case done, tryItOut, tryAgain, openMetaAI, appStore

    var title: String {
        switch self {
        case .getMetaAI: return "Get Meta AI"
        case .continueOn: return "Continue"
        case .openMetaAIToAllow: return "Open Meta AI"
        case .whyNeeded: return "Why does Aster need this?"
        case .whatHappened: return "What happened?"
        case .connectGlasses: return "Connect glasses"
        case .updateInMetaAI: return "Update in Meta AI"
        case .allowMicrophone: return "Continue"
        case .openSettings: return "Open Settings"
        case .openWebPage: return "Open the web page"
        case .copyLink: return "Copy link"
        case .showCode: return "Show a code on my glasses"
        case .showNewCode: return "Show a new code"
        case .showCodeAgain: return "Show code again"
        case .cantSeeCode: return "Can't see a code?"
        case .done: return "Done"
        case .tryItOut: return "Try it out (optional)"
        case .tryAgain: return "Try again"
        case .openMetaAI: return "Open Meta AI"
        case .appStore: return "App Store"
        }
    }
}

/// Why the Meta AI hand-off needs the What happened? recovery (P2-R, UI_SPEC §6.3). The app
/// cannot see Safari, so it never guesses: it asks.
/// The exact fix lines for an update the glasses or this app need, and whether Meta AI is where
/// the owner does it (review fix): an Aster Pocket update is NOT done in Meta AI, and Aster Pocket
/// has no App Store / TestFlight page yet, so that fix is shown with no button.
enum CompatibilityFixCopy {
    static let updateGlasses = "Update your glasses in Meta AI."
    static let updateGlassesApp = "Update Aster's glasses app in Meta AI."
    static let updateAster = "Aster Pocket needs a newer build for these glasses."

    /// True when "Update in Meta AI" actually leads to this fix.
    static func fixedInMetaAI(_ fix: String) -> Bool { fix != updateAster }
}

enum RegistrationOutcome: String, Equatable, Sendable {
    /// The app came back to the foreground after Open Meta AI and no asterpocket:// callback came.
    case noCallbackOnReturn
    /// The 90 s `allowInMetaAI` window passed without a callback.
    case timedOut
}

enum SetupFlowStep: Int, CaseIterable, Equatable, Sendable, Comparable {
    case metaAI = 1, allow, connect, audio, look, done

    static func < (a: SetupFlowStep, b: SetupFlowStep) -> Bool { a.rawValue < b.rawValue }

    /// "Step 2 of 5" (text, read by VoiceOver; no dots). nil on Done.
    var header: String? { self == .done ? nil : "Step \(rawValue) of 5" }

    var title: String {
        switch self {
        case .metaAI: return "Aster lives on your glasses."
        case .allow: return "Allow Aster in Meta AI"
        case .connect: return "Connect your glasses"
        case .audio: return "Let Aster hear you through your glasses"
        case .look: return PairingCopy.lookAtGlasses
        case .done: return "You're set."
        }
    }

    var next: SetupFlowStep { SetupFlowStep(rawValue: rawValue + 1) ?? .done }
    var previous: SetupFlowStep? { SetupFlowStep(rawValue: rawValue - 1) }
}

/// One setup page: title, at most 3 body lines, an optional status (waiting / ok / problem), one
/// primary at the bottom and at most one text button under it (UI_SPEC §6.1).
struct SetupPage: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        /// The waiting dot plus words ("Waiting for Meta AI…").
        case waiting(String)
        /// ✓ plus words ("Glasses connected").
        case ok(String)
        case problem(String, HomeTone)
    }

    let step: SetupFlowStep
    let body: [String]
    let status: Status?
    let primary: SetupAction?
    let text: SetupAction?
    /// The What happened? recovery should open by itself (P2-R trigger).
    var showRecovery = false
    /// Step 5: the web page's host under step 1 (with Copy link), and a meta line.
    var host: String? = nil
    var meta: String? = nil
}

/// What the flow knows besides `SetupEvidence`.
struct SetupFlowContext: Equatable, Sendable {
    var registrationOutcome: RegistrationOutcome?
    /// Open Meta AI attempts that came back without the callback (P2-R "Still stuck?" after 2).
    var failedAllowTries = 0
    var pairing: PairingPhase = .idle
    var host = "the Aster web page"
}

enum SetupFlow {
    /// Seconds the app waits after coming back from Meta AI for its asterpocket:// callback
    /// before asking What happened? [INF: the callback normally arrives with the return].
    static let callbackGraceSeconds: Double = 2.5
    /// After this many hand-offs without a callback, the recovery points at Settings › Help.
    static let stuckAfterTries = 2

    /// Where first run starts (or resumes): the first step without evidence.
    static func firstOpenStep(_ e: SetupEvidence, pairing: PairingPhase) -> SetupFlowStep {
        if !e.registered { return e.metaAIInstalled ? .allow : .metaAI }
        if !e.glassesConnected || e.compatibilityFix != nil { return .connect }
        if !e.micGranted { return .audio }
        if case .paired = pairing { return .done }
        if !e.paired { return .look }
        return .done
    }

    /// What happened? (P2-R) opens by itself: step 2 is showing, nothing is pushed yet, and the
    /// hand-off reported an outcome (no callback on return, or the 90 s timeout).
    static func opensRecovery(current: SetupFlowStep, pathIsEmpty: Bool, outcome: RegistrationOutcome?) -> Bool {
        outcome != nil && current == .allow && pathIsEmpty
    }

    /// The registration outcome now: one reported by the coordinator, or the 90 s timeout.
    static func outcome(_ e: SetupEvidence, reported: RegistrationOutcome?) -> RegistrationOutcome? {
        guard !e.registered else { return nil }
        if let reported { return reported }
        if let a = e.attempt, a.step == .allowInMetaAI, a.failure == nil,
           let limit = SetupStep.allowInMetaAI.timeoutSeconds, e.now - a.startedAt >= limit {
            return .timedOut
        }
        return nil
    }

    static func page(_ step: SetupFlowStep, _ e: SetupEvidence, _ c: SetupFlowContext) -> SetupPage {
        switch step {
        case .metaAI:
            // D11: Meta AI's install state cannot be read (no documented URL scheme). The app
            // only knows it is there once Aster was allowed in it.
            if e.registered {
                return SetupPage(step: step, body: ["This phone keeps it running, in your pocket. First, your glasses need the Meta AI app."],
                                 status: .ok("Meta AI is on this phone"), primary: .continueOn, text: nil)
            }
            return SetupPage(step: step, body: ["This phone keeps it running, in your pocket. First, your glasses need the Meta AI app."],
                             status: nil, primary: .getMetaAI, text: .continueOn)

        case .allow:
            let body = ["Meta AI opens and asks if Aster can use your glasses. Tap Allow there, and it brings you back here."]
            if e.registered {
                return SetupPage(step: step, body: body, status: .ok("Aster is allowed in Meta AI"), primary: .continueOn, text: nil)
            }
            let attempt = e.attempt?.step == .allowInMetaAI ? e.attempt : nil
            if let failure = attempt?.failure {
                return SetupPage(step: step, body: body, status: .problem(failure, .failed), primary: .openMetaAIToAllow,
                                 text: .whatHappened)
            }
            if outcome(e, reported: c.registrationOutcome) != nil {
                return SetupPage(step: step, body: body, status: .waiting("Waiting for Meta AI\u{2026}"),
                                 primary: .openMetaAIToAllow, text: .whatHappened, showRecovery: true)
            }
            if attempt != nil {
                return SetupPage(step: step, body: body, status: .waiting("Waiting for Meta AI\u{2026}"),
                                 primary: .openMetaAIToAllow, text: .whatHappened)
            }
            return SetupPage(step: step, body: body, status: nil, primary: .openMetaAIToAllow,
                             text: c.failedAllowTries > 0 ? .whatHappened : .whyNeeded)

        case .connect:
            let body = ["Put them on, unfolded, near this phone."]
            if let fix = e.compatibilityFix {
                return SetupPage(step: step, body: body, status: .problem(fix, .failed),
                                 primary: CompatibilityFixCopy.fixedInMetaAI(fix) ? .updateInMetaAI : nil, text: nil)
            }
            if e.glassesConnected {
                return SetupPage(step: step, body: body, status: .ok("Glasses connected"), primary: .continueOn, text: nil)
            }
            if let a = e.attempt, a.step == .glassesConnected {
                if let failure = a.failure {
                    return SetupPage(step: step, body: body, status: .problem(failure, .failed), primary: .tryAgain, text: nil)
                }
                if let limit = SetupStep.glassesConnected.timeoutSeconds, e.now - a.startedAt >= limit {
                    return SetupPage(step: step, body: body,
                                     status: .problem("Your glasses didn't connect. Check Bluetooth and that Meta AI sees them, then try again.", .degraded),
                                     primary: .tryAgain, text: nil)
                }
                // No filled button while waiting: a placeholder button is never shown disabled.
                return SetupPage(step: step, body: body, status: .waiting("Looking for your glasses\u{2026}"), primary: nil, text: nil)
            }
            return SetupPage(step: step, body: body, status: nil, primary: .connectGlasses, text: nil)

        case .audio:
            // Copy gate (UI_SPEC §4.2): met by package G removing the phone-mic fallback (D3).
            let body = ["iOS calls this Microphone. Aster uses it for your glasses' microphones only."]
            if e.micGranted {
                return SetupPage(step: step, body: body, status: .ok("Glasses audio is on"), primary: .continueOn, text: nil)
            }
            if e.micDenied {
                return SetupPage(step: step, body: body,
                                 status: .problem("Microphone is off for Aster. Turn it on in Settings.", .failed),
                                 primary: .openSettings, text: nil)
            }
            return SetupPage(step: step, body: body, status: nil, primary: .allowMicrophone, text: nil)

        case .look:
            let p = PairingCopy.page(c.pairing, host: c.host)
            let status: SetupPage.Status?
            if let message = p.message {
                status = p.finished ? .ok(message) : .problem(message, p.messageTone == .normal ? .degraded : p.messageTone)
            } else if let waiting = p.waiting {
                status = .waiting(waiting)
            } else {
                status = nil
            }
            // Code accepted is good news, not a problem.
            if case .entered = c.pairing {
                return SetupPage(step: step, body: p.steps, status: .waiting(PairingCopy.entered), primary: p.primary,
                                 text: p.text, host: p.host, meta: p.meta)
            }
            return SetupPage(step: step, body: p.steps, status: status, primary: p.primary, text: p.text,
                             host: p.host, meta: p.meta)

        case .done:
            return SetupPage(step: step, body: ["Talk to Aster on your glasses. You can put this phone away now."],
                             status: nil, primary: .done, text: .tryItOut)
        }
    }

    /// Done's "Before you use Aster around people" (UI_SPEC §6.6). Reading it (Done) records the
    /// §10.2 rule 7 statement as read.
    static let beforeAroundPeopleTitle = "Before you use Aster around people"
    static let beforeAroundPeople: [String] = [
        "Aster hears only after you start a conversation. It doesn't wake on its own.",
        "People near you may be heard while the mic is open.",
        "The camera works only when you ask.",
        "Saved notes are kept until you delete them, up to 5.",
    ]

    /// Step 2's Why does Aster need this? sheet.
    static let whyNeededTitle = "Why does Aster need this?"
    static let whyNeeded = "Meta AI is how apps reach your glasses. Allowing Aster lets it use the glasses' microphones, speakers and display while Aster is running. You can remove it anytime in Meta AI."
}

// MARK: - P2-R What happened? (UI_SPEC §6.3)

enum MetaAIRecoveryChoice: String, CaseIterable, Equatable, Sendable, Identifiable {
    case websiteOpened, openedNoAsk, nothingOpened

    var id: String { rawValue }

    /// The row in the What happened? list.
    var row: String {
        switch self {
        case .websiteOpened: return "The meta.ai website opened"
        case .openedNoAsk: return "Meta AI opened, but didn't ask"
        case .nothingOpened: return "Nothing opened"
        }
    }

    var title: String {
        switch self {
        case .websiteOpened: return "The website opened, not the app"
        case .openedNoAsk: return "Meta AI didn't ask"
        case .nothingOpened: return "Nothing opened"
        }
    }

    /// Numbered steps (website) or one paragraph (the others). The Notes / Copy link step is
    /// dropped: the SDK opens the registration link itself and never exposes it (UI_SPEC §6.3
    /// engineering gap, checked against MWDATCore 1.0.0: `startRegistration()` takes no URL).
    var lines: [String] {
        switch self {
        case .websiteOpened:
            return ["Aster can only be allowed inside the Meta AI app. Try these in order:",
                    "Force-quit Meta AI (swipe up, then swipe it away) and close the Safari tab. Then tap Try again.",
                    "Still stuck? Delete Meta AI, install it again and open it once."]
        case .openedNoAsk:
            return ["Meta AI may need an update, or your glasses may not be set up in it yet. Open Meta AI, check your glasses are listed, then come back."]
        case .nothingOpened:
            return ["Check that Meta AI is installed and up to date, then try again."]
        }
    }

    /// Whether `lines` are numbered steps (after the first, introductory line).
    var numbered: Bool { self == .websiteOpened }

    var primary: SetupAction {
        switch self {
        case .websiteOpened, .nothingOpened: return .tryAgain
        case .openedNoAsk: return .openMetaAI
        }
    }

    /// The text button under the primary (the website page's App Store link sits inline).
    var text: SetupAction? {
        switch self {
        case .websiteOpened: return .appStore
        case .openedNoAsk: return .tryAgain
        case .nothingOpened: return .getMetaAI
        }
    }
}

enum MetaAIRecoveryCopy {
    static let title = "No answer from Meta AI yet"
    static let body = "If a web page opened instead of the Meta AI app, that's why. Aster can only be allowed inside the app."
    static let listLabel = "What happened?"
    static let untested = "Not yet tested with Meta's link."
    static let stillStuck = "Still stuck? Settings \u{203A} Help shows what to send us."

    /// "Still stuck?" appears after 2 hand-offs without a callback. Nothing is sent automatically.
    static func showsStillStuck(failedTries: Int) -> Bool { failedTries >= SetupFlow.stuckAfterTries }
}
