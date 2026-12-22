// LensDisplay: owns the MWDATDisplay capability; latest-wins serialized send.
// Owner: P2 (was G1). DO NOT import SwiftUI here (MWDATDisplay name clashes).
//
// Portions adapted from hermes-glasses (HermesGlasses/Services/HermesDisplayManager.swift,
// commit cc6b31af): attach lifecycle (addDisplay + statePublisher + start, pending
// view flushed on `.started`) and the serialized "newest queued view wins, one
// send in flight" pipeline. Changed here: per-call results with nonces and
// timings, ProbeLog evidence, serialized clear, and (P2, 2026-10-01) the frame-class
// send policy and a display started per conversation. The legacy `LensCard` path was
// removed in the P0 cleanup (2026-10-01): every send is a `LensFrame`.
//
// MIT License
//
// Copyright (c) 2026 Prasanth Sasikumar
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.
//
// Contract (INTERFACES.md "Glasses"; docs/EXPERIENCE_IMPL_PLAN.md §3, P2):
// - `attach(to:)` after GlassesSession.start(): `addDisplay()` only. The display is
//   NOT started on attach (LENS_EXPERIENCE.md §4.4: nothing is sent and no display
//   session starts on don, T1 / G9), unless `startOnAttach` (internal flag mirroring
//   `ExperienceSettings.holdDisplayForWear`, the H12 outcome [HW H12]).
//   Only one display capability per session (Meta display-overview).
// - `startDisplay()` / `stopDisplay()`: per conversation (D10). LensController calls them.
// - `submit(_:)` / `enqueue(_:completion:)` (frame model, §9.2): one send in flight,
//   latest wins, <= 2 sends/s, cosmetic frames wait out a 300 ms merge window and are
//   held back while a 2-button card is up (`LensSendPolicy`). Mic-truth and content
//   frames are never delayed by the merge window. A frame never restarts a stopped
//   display: restarts are LensController's decision (LENS DISMISSED, backoff).
//   A waiting frame superseded by a newer frame with the SAME logical id (the same
//   card with a new rail) is answered with the newer frame's result.
// - Every frame send is logged as `card_sent {kind, chars, ok, frame_id, cls, nonce,
//   queue_ms, ms}` after the SDK call returns, plus `card_send_ok` / `card_send_err`.
//   "Sent" is NOT "shown" (PM 2, Meta discussion #305): only a click proves render.
// - Button clicks are yielded on `frameTaps` and logged as "lens_click" (and
//   "card_seen_click" with Δt since send for I see it).
// - A successful send that replaces a card already on the lens logs
//   "card_replaced" {nonce (old), by (new nonce), by_card, on_screen_ms}, so the
//   probe can tell a burst card replaced by an app card from one never seen.
// - Display is documented to dim at 20 s and sleep at 25 s of inactivity; sleep
//   does not end the session (docs). Nothing here has been observed on hardware.
// - s1023 (critique CR-8): a detach forgets that the display was wanted, so a re-attach after a lens re-create never
//   starts the display by itself (it skipped LensController's foreground gate and its hidden / thermal / call-screen
//   / DWA checks); LensController's `.attached` start decides. `lastStopAt` times the idle frame's settle (L2c).

import Foundation
import MWDATCore
import MWDATDisplay

/// Mirror of MWDATDisplay.DisplayState for SwiftUI files.
enum LensDisplayState: String, Sendable {
    case detached, starting, started, stopping, stopped
}

struct LensSendResult: Sendable {
    let nonce: String
    let card: String
    let ok: Bool
    let error: String?
    let sentMonoNs: UInt64
    let completedMonoNs: UInt64
    /// True if a newer card superseded this one before it was sent.
    let superseded: Bool

    /// Not a lens fault: the frame was replaced, merged or held back by the send policy.
    var isPolicyOutcome: Bool { superseded || error == LensDisplay.heldBack }
}

/// Why a frame is sent and how long the governor held it (STABILITY_SPEC §6.1 `card_sent`).
struct LensSendMeta: Equatable, Sendable {
    /// content / mic / stop_entry / rail / cosmetic / resend / ruler
    var why: String
    var heldMs: Double = 0

    init(why: String, heldMs: Double = 0) {
        self.why = why
        self.heldMs = heldMs
    }

    static let unspecified = LensSendMeta(why: "content")
}

/// One successful frame send, for the lens metrics (`LensMetricsAccumulator`).
struct LensTransmitRecord: Sendable {
    let frame: LensFrame
    let meta: LensSendMeta
    /// Monotonic seconds when the SDK call returned.
    let completedAt: Double
    /// How long the frame it replaced was on screen (nil for the first frame after a clear / start).
    let replacedOnScreenMs: Double?
}

enum LensDisplayError: Error, Sendable {
    case sdk(String)
}

/// Lifecycle facts LensController needs to derive availability (§4.1 LENS rows, §4.4).
enum LensDisplayEvent: Sendable, Equatable {
    case attached
    case detached
    case started
    /// `.stopped` while the app wanted the display and did not stop it (Back, system, or a
    /// disconnect still to be reported). LensController tells them apart [HW H11].
    case stoppedUnrequested
    /// Two consecutive starts in this attach got no `.started` within 1.5 s (FIX_PLAN §2.3): the
    /// glasses' display app is not answering. LensController forwards it to GlassesSession.
    case unresponsive
}

/// One finished `display.start()` (Diagnostics "Last display start", lifecycle health).
struct LensDisplayStartResult: Sendable, Equatable {
    let ok: Bool
    /// DisplayStartWait verdict log name ("started", "no_started", "timeout", "refused", ...).
    let verdict: String
    let ms: Double
    /// The 4 s first-start cap applied (first start within 20 s of the session create).
    let firstStartCap: Bool
}

@MainActor
final class LensDisplay {
    /// Error string of a cosmetic frame held back by the send policy (focus safety, §3.3).
    nonisolated static let heldBack = "held_back"

    /// Single-consumer stream of clicks on frames sent with `submit(_:)` (consumer: LensController).
    let frameTaps: AsyncStream<LensActionTap>
    private let frameTapContinuation: AsyncStream<LensActionTap>.Continuation
    /// Last frame successfully handed to the SDK with `submit(_:)` ("sent", never "shown").
    private(set) var currentFrame: LensFrame?
    /// Lifecycle observer (single: LensController). Called on the main actor.
    var onEvent: (@MainActor (LensDisplayEvent) -> Void)?
    /// Every successful frame send (LensController's metrics).
    var onTransmit: (@MainActor (LensTransmitRecord) -> Void)?
    /// A frame merged into an identical waiting / in-flight job (`lens_send_skipped`).
    var onSkipped: (@MainActor (String) -> Void)?
    /// The frame waiting to be sent (latest wins), if any. Read by the repaint governor.
    var waitingFrame: LensFrame? { waiting?.frame }

    private(set) var state: LensDisplayState = .detached
    /// Nonce of the last frame successfully handed to the SDK.
    private(set) var currentNonce: String?
    var isAttached: Bool {
        #if DEBUG
        if debugAttached { return true }
        #endif
        return display != nil
    }
    /// s1023 L2c: when the display was last stopped (monotonic seconds: the app's stop, a detach of a started display,
    /// or a `.stopped` after it had started). The idle frame's display start waits `IdleStartPolicy.settleRemaining`.
    private(set) var lastStopAt: Double?

    /// How long a send / start waits for Display to reach `.started` (the overall cap) [HW].
    /// A start issued by the app fails sooner, after `DisplayStartWait.noStartedFailAfter` (1.5 s)
    /// without `.started`, except for the first start within 20 s of a session create (FIX_PLAN §2.3).
    var startWaitSeconds: Double = DisplayStartWait.cap
    /// Every finished `display.start()` (AppModel: lifecycle health and Diagnostics).
    var onStartResult: (@MainActor (LensDisplayStartResult) -> Void)?
    /// The last finished start, for Diagnostics.
    private(set) var lastStartResult: LensDisplayStartResult?
    /// Start the display as soon as it is attached (H12 "hold for the wear" outcome) [HW H12].
    var startOnAttach = false
    #if DEBUG
    /// Patch M4 crash hunt (Debug only): with no DAT display attached, every send succeeds at once (hosted tests).
    var debugAcceptSendsForTests = false
    /// s1023 (Debug only): hosted tests stand in for an attached, stopped display without DAT. `startDisplay()` counts
    /// the starts and answers `debugStartResultForTests` at once.
    private(set) var debugStartsForTests = 0
    var debugStartResultForTests = true
    private var debugAttached = false
    /// s1023 CR-8 (Debug only): whether the display is wanted (a re-attach must never find it set).
    var debugDisplayWantedForTests: Bool { displayWanted }
    /// s1025 r2 (Debug only): with sends accepted, a card's send (an app or model card id) waits until the test answers
    /// it (25 Oct: the compare card's sends timed out after the lens came back). Other frames go at once.
    /// Next phone build (int-next-3 fix-up): a machine decision card's send too (`HandsLensCopy.decisionFramePrefix`).
    /// W2 capture (the c8 fix-up): and a capture card's (`CaptureCard.idPrefix`).
    var debugHoldCardSendsForTests = false
    private var debugHeldSends: [(frame: LensFrame, nonce: String, requested: UInt64,
                                  completion: @MainActor (LensSendResult) -> Void)] = []
    var debugHeldSendCountForTests: Int { debugHeldSends.count }

    /// Answers every held card send: acknowledged, or failed with `error` (default: the glasses' display timeout).
    func debugAnswerHeldSendsForTests(ok: Bool, error: String? = nil) {
        let held = debugHeldSends
        debugHeldSends.removeAll()
        for h in held {
            if ok { currentFrame = h.frame }
            h.completion(LensSendResult(nonce: h.nonce, card: "card", ok: ok,
                                        error: ok ? nil : (error ?? "Display error: Timed out waiting for display response"),
                                        sentMonoNs: h.requested, completedMonoNs: ProbeClock.monoNs(), superseded: false))
        }
    }

    func debugAttachForTests() {
        if display != nil || debugAttached { detach() }
        generation += 1
        debugAttached = true
        state = .stopped
        stopRequested = false
        attachedAtNs = ProbeClock.monoNs()
        startsSinceAttach = 0
        startWait.reset()
        onEvent?(.attached)
    }

    /// The glasses stopped the stand-in display themselves (the wearer's two-finger dismiss, or the system).
    func debugStopByGlassesForTests() {
        guard debugAttached else { return }
        if state == .started || state == .starting { lastStopAt = Self.nowSeconds() }
        state = .stopped
        currentFrame = nil
        currentNonce = nil
        if displayWanted { onEvent?(.stoppedUnrequested) }
    }
    #endif

    private let log: ProbeLog
    private var display: Display?
    private var tokens: [any AnyListenerToken] = []
    /// Incremented on every attach/detach so late SDK callbacks from an old
    /// capability are ignored.
    private var generation = 0
    /// The app asked for the display to be started and has not stopped it.
    private var displayWanted = false
    /// `stop()` was issued by the app; the following `.stopped` is not unrequested.
    private var stopRequested = false
    private var startTask: Task<Bool, Never>?
    /// When the capability was attached (≈ the session create): the first start within
    /// `SessionLifecyclePolicy.dwaProbeWindow` of it keeps the 4 s cap.
    private var attachedAtNs: UInt64?
    private var startsSinceAttach = 0
    /// Consecutive no-`.started` failures in this attach (FIX_PLAN §2.3).
    private var startWait = DisplayStartWait()

    /// send monotonic time per nonce (bounded), for Seen Δt.
    private var sentAt: [String: UInt64] = [:]
    private var sentOrder: [String] = []
    private static let sentAtLimit = 64
    /// Completion time of the last frame send (rate limit, §9.2).
    private var lastSendMonoNs: UInt64?

    // Latest-wins queue: at most one job waiting, at most one in flight.
    fileprivate enum Payload {
        case frame(LensFrame)
        case clear
    }
    fileprivate struct Job {
        let payload: Payload
        let nonce: String
        let requestedMonoNs: UInt64
        var completions: [@MainActor (LensSendResult) -> Void]
        var meta: LensSendMeta = .unspecified
    }
    private var waiting: Job?
    /// The frame currently being handed to the SDK (focus-safety reference while in flight; the
    /// repaint governor compares with it).
    private(set) var inFlightFrame: LensFrame?
    /// Callers whose identical frame merged into the job in flight (answered with its result).
    private var inFlightJoined: [@MainActor (LensSendResult) -> Void] = []
    private var draining = false

    init(log: ProbeLog = .shared) {
        self.log = log
        var capturedFrames: AsyncStream<LensActionTap>.Continuation!
        self.frameTaps = AsyncStream(bufferingPolicy: .unbounded) { capturedFrames = $0 }
        self.frameTapContinuation = capturedFrames
    }

    // MARK: - Lifecycle

    /// Adds Display to a started session. Throws LensDisplayError. The display is not
    /// started here (§4.4) unless `startOnAttach`. A previous capability is detached first.
    func attach(to session: DeviceSession) throws {
        if display != nil { detach() }
        let t0 = ProbeClock.monoNs()
        let capability: Display
        do {
            capability = try session.addDisplay()
        } catch {
            log.log("display_attach", data: ["ok": false, "error": .string(error.description)])
            throw LensDisplayError.sdk(error.description)
        }
        generation += 1
        let gen = generation
        display = capability
        state = Self.map(capability.state)
        stopRequested = false
        attachedAtNs = t0
        startsSinceAttach = 0
        startWait.reset()
        let token = capability.statePublisher.listen { [weak self] newState in
            Task { @MainActor in self?.handleState(newState, generation: gen) }
        }
        tokens.append(token)
        if startOnAttach || displayWanted {
            displayWanted = true
            capability.start()
        }
        log.log("display_attach", data: [
            "ok": true,
            "device": .string(session.deviceId),
            "started": .bool(displayWanted),
            "ms": .double(ProbeClock.ms(from: t0, to: ProbeClock.monoNs())),
        ])
        onEvent?(.attached)
    }

    /// Stops and forgets the display capability. Any waiting job is answered
    /// with `ok:false, error:"detached"`.
    func detach() {
        generation += 1
        if let job = waiting {
            waiting = nil
            finish(job, failure(job, "detached"))
        }
        tokens.removeAll()
        var had = display != nil
        #if DEBUG
        if debugAttached { had = true }
        debugAttached = false
        #endif
        if state == .started || state == .starting { lastStopAt = Self.nowSeconds() }
        stopRequested = true
        // s1023 CR-8: the next capability starts only when LensController asks (its gate), never on attach.
        displayWanted = false
        display?.stop()
        display = nil
        state = .detached
        currentFrame = nil
        currentNonce = nil
        startTask?.cancel()
        startTask = nil
        attachedAtNs = nil
        startsSinceAttach = 0
        startWait.reset()
        log.log("display_detach")
        if had { onEvent?(.detached) }
    }

    /// Starts the display for a conversation (§4.4: per conversation, not per wear [HW H12]).
    /// Returns true once `DisplayState` is `.started` (bounded by `startWaitSeconds`).
    /// Concurrent calls share one start.
    func startDisplay() async -> Bool {
        #if DEBUG
        if display == nil, debugAttached {
            displayWanted = true
            stopRequested = false
            if state == .started { return true }
            debugStartsForTests += 1
            if debugStartResultForTests { state = .started }
            return debugStartResultForTests
        }
        #endif
        guard let display else { return false }
        displayWanted = true
        stopRequested = false
        if display.state == .started { return true }
        if let running = startTask { return await running.value }
        let task = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            return await self.runStart(display)
        }
        startTask = task
        let ok = await task.value
        if startTask == task { startTask = nil }
        return ok
    }

    private func runStart(_ display: Display) async -> Bool {
        let t0 = ProbeClock.monoNs()
        let gen = generation
        startsSinceAttach += 1
        let fresh = startsSinceAttach == 1
            && attachedAtNs.map { ProbeClock.ms(from: $0, to: t0) / 1000 < SessionLifecyclePolicy.dwaProbeWindow } == true
        if display.state != .starting { display.start() }
        let verdict = await waitStartedVerdict(display, firstStartInFreshSession: fresh)
        let ok = verdict == .started
        let ms = ProbeClock.ms(from: t0, to: ProbeClock.monoNs())
        log.log("display_start", data: ["ok": .bool(ok), "state": .string(Self.map(display.state).rawValue),
                                        "ms": .double(ms), "verdict": .string(verdict.logName),
                                        "first_start_cap": .bool(fresh)])
        guard gen == generation else { return ok }
        let result = LensDisplayStartResult(ok: ok, verdict: verdict.logName, ms: ms, firstStartCap: fresh)
        lastStartResult = result
        onStartResult?(result)
        if startWait.record(verdict, usedFirstStartCap: fresh) {
            log.log("display_unresponsive", data: ["after_starts": .int(DisplayStartWait.unresponsiveAfter)])
            onEvent?(.unresponsive)
        }
        return ok
    }

    /// An app-issued start: polls every 100 ms and asks `DisplayStartWait` (fail after 1.5 s
    /// without `.started`; 4 s for the first start in a fresh session) [HW].
    private func waitStartedVerdict(_ display: Display, firstStartInFreshSession: Bool) async -> DisplayStartWait.Verdict {
        let t0 = ProbeClock.monoNs()
        var sawStarting = display.state == .starting
        var reissued = false
        while true {
            if Task.isCancelled || self.display !== display { return .failed("cancelled") }
            let mapped = Self.map(display.state).rawValue
            if display.state == .starting { sawStarting = true }
            let elapsed = ProbeClock.ms(from: t0, to: ProbeClock.monoNs()) / 1000
            let verdict = DisplayStartWait.verdict(elapsed: elapsed, state: mapped, sawStarting: sawStarting,
                                                   issuedStart: true, firstStartInFreshSession: firstStartInFreshSession,
                                                   cap: startWaitSeconds)
            if verdict != .keepWaiting { return verdict }
            if display.state == .stopped, !sawStarting, !reissued, elapsed >= 0.1 {
                // start() issued while the display was still stopping: issue it once more.
                reissued = true
                display.start()
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Stops the display at the end of a conversation so the glasses get their own display
    /// back (§4.4). A waiting frame is answered with `display_stopped`.
    func stopDisplay() async {
        displayWanted = false
        startTask?.cancel()
        startTask = nil
        if let job = waiting, job.payload.isFrame {
            waiting = nil
            finish(job, failure(job, "display_stopped"))
        }
        #if DEBUG
        if display == nil, debugAttached {
            currentFrame = nil
            currentNonce = nil
            if state == .started { lastStopAt = Self.nowSeconds() }
            state = .stopped
            return
        }
        #endif
        guard let display else { return }
        currentFrame = nil
        currentNonce = nil
        guard display.state != .stopped else { return }
        stopRequested = true
        lastStopAt = Self.nowSeconds()
        display.stop()
        log.log("display_stop", data: ["state": .string(Self.map(display.state).rawValue)])
    }

    // MARK: - Sending

    /// Sends a frame-model frame (LENS_EXPERIENCE.md §9.2). Serialized, latest wins, policy applied.
    @discardableResult
    func submit(_ frame: LensFrame) async -> LensSendResult {
        await withCheckedContinuation { (c: CheckedContinuation<LensSendResult, Never>) in
            enqueue(frame) { c.resume(returning: $0) }
        }
    }

    /// Same as `submit`, but enqueues synchronously so callers on the main actor keep their
    /// submission order (state frames must never arrive out of order, T2).
    func enqueue(_ frame: LensFrame, completion: @escaping @MainActor (LensSendResult) -> Void) {
        enqueue(.frame(frame), meta: .unspecified, completion: completion)
    }

    /// Same, with why the frame is sent (`card_sent.why`, `held_ms`).
    func enqueue(_ frame: LensFrame, meta: LensSendMeta, completion: @escaping @MainActor (LensSendResult) -> Void) {
        enqueue(.frame(frame), meta: meta, completion: completion)
    }

    /// After a display reconnect, `.started` or a voice reconnect: send the frame the CURRENT
    /// state calls for (derived by the caller). An expired card is never revived (PM 8).
    @discardableResult
    func resend(_ derived: LensFrame) async -> LensSendResult {
        await submit(derived)
    }

    /// Clears the lens (serialized with sends, latest wins). A display that is not started
    /// has nothing on it: the clear is skipped (it never restarts the display).
    func clear() async {
        let result = await withCheckedContinuation { (c: CheckedContinuation<LensSendResult, Never>) in
            enqueue(.clear, meta: .unspecified) { c.resume(returning: $0) }
        }
        if result.ok {
            currentFrame = nil
            currentNonce = nil
        }
    }

    private func enqueue(_ payload: Payload, meta: LensSendMeta, completion: @escaping @MainActor (LensSendResult) -> Void) {
        let nonce = Self.makeNonce()
        let requested = ProbeClock.monoNs()
        var job = Job(payload: payload, nonce: nonce, requestedMonoNs: requested, completions: [completion], meta: meta)
        guard display != nil else {
            #if DEBUG
            if debugAcceptSendsForTests {
                if debugHoldCardSendsForTests, case .frame(let frame) = payload,
                   ["a_", "c_", HandsLensCopy.decisionFramePrefix, CaptureCard.idPrefix].contains(where: { frame.id.hasPrefix($0) }) {
                    debugHeldSends.append((frame, nonce, requested, completion))
                    return
                }
                // Patch M4 crash hunt (Debug only): the hosted tests stand in for a started display.
                if case .frame(let frame) = payload { currentFrame = frame }
                completion(LensSendResult(nonce: nonce, card: name(of: payload), ok: true, error: nil, sentMonoNs: requested,
                                          completedMonoNs: ProbeClock.monoNs(), superseded: false))
                return
            }
            #endif
            completion(failure(job, "not_attached"))
            return
        }
        if case .frame(let frame) = payload {
            // STABILITY_SPEC §1.3: an identical frame is never sent twice. Compared with the LAST frame
            // in the queue only; no new nonce and no send in any merge case. The second safety net under
            // the repaint governor (pairing, self test and explicit re-sends reach here directly).
            // A waiting clear is a different payload: the frame queues behind it (never merges past it).
            let merge = waiting.map { $0.payload.isClear } == true
                ? LensQueueMerge.enqueue : LensQueueMerge.decide(frame, waiting: waiting?.frame, inFlight: inFlightFrame)
            switch merge {
            case .joinWaiting:
                waiting?.completions.append(completion)
                logSkipped(frame, "identical_waiting")
                return
            case .joinInFlight:
                inFlightJoined.append(completion)
                logSkipped(frame, "identical_inflight")
                return
            case .supersedeWaitingJoinInFlight:
                // The payload is the newer truth: the older waiting frame must never land last (T2).
                if let old = waiting {
                    waiting = nil
                    log.log("card_superseded", data: ["nonce": .string(old.nonce), "card": .string(name(of: old.payload)),
                                                      "by": "inflight"])
                    let now = ProbeClock.monoNs()
                    finish(old, LensSendResult(nonce: old.nonce, card: name(of: old.payload), ok: false, error: "superseded",
                                               sentMonoNs: old.requestedMonoNs, completedMonoNs: now, superseded: true))
                }
                inFlightJoined.append(completion)
                logSkipped(frame, "identical_inflight")
                return
            case .enqueue:
                break
            }
            // Focus safety (§3.3): cosmetic frames are held back under a 2-button card,
            // and never displace a waiting content / mic-truth frame.
            let drop = [currentFrame, inFlightFrame, waiting?.frame].contains { LensSendPolicy.shouldDrop(frame, current: $0) }
            if drop || (waiting?.frame.map { !LensSendPolicy.mayReplaceWaiting($0, with: frame) } ?? false) {
                log.log("card_held_back", data: ["frame_id": .string(frame.id), "cls": .string(frame.cls.rawValue)])
                completion(LensSendResult(nonce: nonce, card: frame.kindName, ok: false, error: Self.heldBack,
                                          sentMonoNs: requested, completedMonoNs: requested, superseded: false))
                return
            }
        }
        if let old = waiting {
            if let oldFrame = old.frame, let newFrame = job.payload.frameValue, oldFrame.id == newFrame.id {
                // Same logical card, newer rail/note: its callers get the newer frame's result.
                job.completions = old.completions + job.completions
                log.log("card_merged", data: ["frame_id": .string(newFrame.id), "nonce": .string(old.nonce),
                                              "by": .string(nonce)])
            } else {
                let now = ProbeClock.monoNs()
                log.log("card_superseded", data: [
                    "nonce": .string(old.nonce),
                    "card": .string(name(of: old.payload)),
                    "by": .string(nonce),
                ])
                finish(old, LensSendResult(nonce: old.nonce, card: name(of: old.payload), ok: false, error: "superseded",
                                           sentMonoNs: old.requestedMonoNs, completedMonoNs: now, superseded: true))
            }
        }
        waiting = job
        if !draining {
            draining = true
            Task { await self.drain() }
        }
    }

    private func drain() async {
        while waiting != nil {
            // Wait out the rate limit / merge window for whatever is CURRENTLY waiting, in short
            // slices, so a mic-truth frame that replaces a cosmetic one is not held by its merge.
            while let job = waiting {
                let wait = sendDelay(for: job)
                if wait <= 0 { break }
                try? await Task.sleep(nanoseconds: UInt64(min(wait, 0.05) * 1_000_000_000))
            }
            guard let job = waiting else { break }
            waiting = nil
            inFlightFrame = job.frame
            inFlightJoined = []
            let result = await transmit(job)
            inFlightFrame = nil
            let joined = inFlightJoined
            inFlightJoined = []
            finish(job, result)
            for completion in joined { completion(result) }
        }
        draining = false
    }

    private func sendDelay(for job: Job) -> Double {
        let now = ProbeClock.monoNs()
        let nowS = Double(now) / 1e9
        let last = lastSendMonoNs.map { Double($0) / 1e9 }
        switch job.payload {
        case .frame(let frame):
            return LensSendPolicy.delay(for: frame, lastSendAt: last, now: nowS, requestedAt: Double(job.requestedMonoNs) / 1e9)
        case .clear:
            guard let last else { return 0 }
            return max(0, LensTiming.minSendInterval - (nowS - last))
        }
    }

    private func transmit(_ job: Job) async -> LensSendResult {
        guard let display else { return failure(job, "not_attached") }
        let gen = generation
        switch job.payload {
        case .frame:
            // Frames never restart the display; they wait only for a start already in progress.
            if !(await waitStarted(display, issuedStart: false)) {
                return failure(job, "display_not_started:\(Self.map(display.state).rawValue)")
            }
        case .clear:
            if display.state != .started {
                return LensSendResult(nonce: job.nonce, card: "clear", ok: true, error: nil,
                                      sentMonoNs: job.requestedMonoNs, completedMonoNs: ProbeClock.monoNs(), superseded: false)
            }
        }
        guard gen == generation else { return failure(job, "detached") }

        let start = ProbeClock.monoNs()
        let cardName = name(of: job.payload)
        do {
            switch job.payload {
            case .frame(let frame):
                let nonce = job.nonce
                let frameId = frame.id
                let view = LensFrameRenderer.makeView(for: frame, nonce: nonce) { [weak self] action in
                    Task { @MainActor in self?.handleFrameClick(action, frameId: frameId, nonce: nonce) }
                }
                remember(nonce: nonce, at: start)
                let previousNonce = currentNonce
                var data: [String: JSONValue] = [
                    "nonce": .string(nonce), "card": .string(cardName), "kind": .string(cardName),
                    "frame_id": .string(frameId), "cls": .string(frame.cls.rawValue),
                    "chars": .int(Self.visibleCharacters(frame)),
                    "queue_ms": .double(ProbeClock.ms(from: job.requestedMonoNs, to: start)),
                    // STABILITY_SPEC §6.1: why it went, how long the governor held it, rail-only.
                    "why": .string(job.meta.why), "held_ms": .double((job.meta.heldMs * 10).rounded() / 10),
                    "rail_only": .bool(frame.railOnly),
                ]
                // Patch M2 V14: the v2 fields (screen, groups, mode, captions, photo, text hash; never the text).
                if let v2 = frame.v2 { data.merge(v2.logFields) { current, _ in current } }
                do {
                    try await display.send(view)
                } catch {
                    data["ok"] = false
                    data["error"] = .string((error as? DisplayError)?.description ?? String(describing: error))
                    data["ms"] = .double(ProbeClock.ms(from: start, to: ProbeClock.monoNs()))
                    log.log("card_sent", data: data)
                    throw error
                }
                let end = ProbeClock.monoNs()
                lastSendMonoNs = end
                if gen == generation {
                    logReplaced(previousNonce, by: nonce, cardName: cardName, end: end)
                    let replacedMs = previousNonce.flatMap { sentAt[$0] }.map { ProbeClock.ms(from: $0, to: end) }
                    currentFrame = frame
                    currentNonce = nonce
                    onTransmit?(LensTransmitRecord(frame: frame, meta: job.meta, completedAt: Double(end) / 1e9,
                                                   replacedOnScreenMs: previousNonce == nil ? nil : replacedMs))
                }
                data["ok"] = true
                data["ms"] = .double(ProbeClock.ms(from: start, to: end))
                log.log("card_sent", data: data)   // "sent", never "shown" (PM 2)
                log.log("card_send_ok", data: ["nonce": .string(nonce), "card": .string(cardName),
                                               "ms": .double(ProbeClock.ms(from: start, to: end))])
                return LensSendResult(nonce: nonce, card: cardName, ok: true, error: nil,
                                      sentMonoNs: start, completedMonoNs: end, superseded: false)
            case .clear:
                try await display.clearDisplay()
                let end = ProbeClock.monoNs()
                lastSendMonoNs = end
                log.log("display_clear", data: ["ok": true, "ms": .double(ProbeClock.ms(from: start, to: end))])
                return LensSendResult(nonce: job.nonce, card: cardName, ok: true, error: nil,
                                      sentMonoNs: start, completedMonoNs: end, superseded: false)
            }
        } catch {
            let end = ProbeClock.monoNs()
            let message = (error as? DisplayError)?.description ?? String(describing: error)
            log.log(job.payload.isClear ? "display_clear" : "card_send_err", data: [
                "ok": false,
                "nonce": .string(job.nonce),
                "card": .string(cardName),
                "error": .string(message),
                "ms": .double(ProbeClock.ms(from: start, to: end)),
            ])
            return LensSendResult(nonce: job.nonce, card: cardName, ok: false, error: message,
                                  sentMonoNs: start, completedMonoNs: end, superseded: false)
        }
    }

    /// Waits (bounded) for `.started`. Without `issuedStart`, a `.stopped` display fails at once.
    private func waitStarted(_ display: Display, issuedStart: Bool) async -> Bool {
        if display.state == .started { return true }
        if !issuedStart && display.state == .stopped { return false }
        let deadline = ProbeClock.monoNs() + UInt64(startWaitSeconds * 1_000_000_000)
        var sawStarting = display.state == .starting
        var reissued = false
        while ProbeClock.monoNs() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if Task.isCancelled { return false }
            if self.display !== display { return false }
            switch display.state {
            case .started: return true
            case .starting: sawStarting = true
            case .stopped where sawStarting: return false   // the start was refused
            case .stopped where !issuedStart: return false
            case .stopped where !reissued:
                // start() issued while the display was still stopping: issue it once more.
                reissued = true
                display.start()
            default: break
            }
        }
        return display.state == .started
    }

    // MARK: - SDK callbacks (main actor)

    private func handleState(_ newState: DisplayState, generation gen: Int) {
        guard gen == generation else { return }
        let mapped = Self.map(newState)
        let previous = state
        state = mapped
        log.log("display_state", data: ["state": .string(mapped.rawValue), "requested_stop": .bool(stopRequested),
                                        "wanted": .bool(displayWanted)])
        switch newState {
        case .started:
            if previous != .started { onEvent?(.started) }
        case .stopped:
            currentFrame = nil
            currentNonce = nil
            if previous == .started || previous == .starting || previous == .stopping { lastStopAt = Self.nowSeconds() }
            let unrequested = !stopRequested && displayWanted
            stopRequested = false
            if unrequested {
                log.log("display_stopped_unrequested")
                onEvent?(.stoppedUnrequested)
            }
        case .starting, .stopping:
            break
        }
    }

    private func handleFrameClick(_ action: LensAction, frameId: String, nonce: String) {
        let now = ProbeClock.monoNs()
        let since = sentAt[nonce].map { ProbeClock.ms(from: $0, to: now) }
        var data: [String: JSONValue] = ["action": .string(action.rawValue), "frame_id": .string(frameId),
                                         "nonce": .string(nonce), "current": .bool(nonce == currentNonce)]
        if let since { data["since_send_ms"] = .double(since) }
        log.log(action == .confirmSeen ? "card_seen_click" : "lens_click", data: data)
        frameTapContinuation.yield(LensActionTap(action: action, frameId: frameId, nonce: nonce, monoNs: now, sinceSendMs: since))
    }

    // MARK: - Helpers

    private static func nowSeconds() -> Double { Double(ProbeClock.monoNs()) / 1_000_000_000 }

    /// A short random nonce per send (4 chars, no look-alikes): click Δt and card_replaced logs.
    static func makeNonce() -> String {
        let alphabet = Array("abcdefghijkmnpqrstuvwxyz23456789")
        return String((0..<4).map { _ in alphabet.randomElement()! })
    }

    private func logSkipped(_ frame: LensFrame, _ why: String) {
        log.log("lens_send_skipped", data: ["frame_id": .string(frame.id), "why": .string(why)])
        onSkipped?(why)
    }

    private func finish(_ job: Job, _ result: LensSendResult) {
        for completion in job.completions { completion(result) }
    }

    private func logReplaced(_ previousNonce: String?, by nonce: String, cardName: String, end: UInt64) {
        guard let previousNonce, previousNonce != nonce else { return }
        var replaced: [String: JSONValue] = ["nonce": .string(previousNonce), "by": .string(nonce),
                                             "by_card": .string(cardName)]
        if let at = sentAt[previousNonce] { replaced["on_screen_ms"] = .double(ProbeClock.ms(from: at, to: end)) }
        log.log("card_replaced", data: replaced)
    }

    private func remember(nonce: String, at ns: UInt64) {
        sentAt[nonce] = ns
        sentOrder.append(nonce)
        if sentOrder.count > Self.sentAtLimit {
            let drop = sentOrder.removeFirst()
            sentAt[drop] = nil
        }
    }

    private func name(of payload: Payload) -> String {
        switch payload {
        case .frame(let frame): return frame.kindName
        case .clear: return "clear"
        }
    }

    private func failure(_ job: Job, _ error: String) -> LensSendResult {
        let now = ProbeClock.monoNs()
        log.log(job.payload.isClear ? "display_clear" : "card_send_err", data: [
            "ok": false,
            "nonce": .string(job.nonce),
            "card": .string(name(of: job.payload)),
            "error": .string(error),
        ])
        return LensSendResult(nonce: job.nonce, card: name(of: job.payload), ok: false, error: error,
                              sentMonoNs: now, completedMonoNs: now, superseded: false)
    }

    private static func map(_ state: DisplayState) -> LensDisplayState {
        switch state {
        case .starting: return .starting
        case .started: return .started
        case .stopping: return .stopping
        case .stopped: return .stopped
        }
    }

    /// Characters on the frame's plate and note (rail and button labels excluded), for logs.
    static func visibleCharacters(_ frame: LensFrame) -> Int {
        if let v2 = frame.v2 { return v2.visibleCharacters }
        var n = frame.note?.text.count ?? 0
        switch frame.content {
        case .none: break
        case .some(.points), .some(.place), .some(.pictureView), .some(.agenda):
            // Patch M4 Step 0: counted as the legacy equivalent.
            var legacy = frame
            legacy.content = frame.content?.legacyEquivalent
            return visibleCharacters(legacy)
        case .some(.leave):
            // Wave 2 leave-now: counted as the legacy equivalent too.
            var legacy = frame
            legacy.content = frame.content?.legacyEquivalent
            return visibleCharacters(legacy)
        case .some(.capture):
            // Wave 2 capture: counted as the legacy equivalent too.
            var legacy = frame
            legacy.content = frame.content?.legacyEquivalent
            return visibleCharacters(legacy)
        case .answer(let hero, let lines, let p): n += hero.count + lines.reduce(0) { $0 + $1.count } + (p?.text.count ?? 0)
        case .figure(let value, let caption, let p): n += value.count + caption.count + p.text.count
        case .compare(let topic, let rows, _, let p):
            n += topic.count + rows.reduce(0) { $0 + $1.label.count + $1.value.count } + (p?.text.count ?? 0)
        case .list(let topic, let page, let items): n += topic.count + (page?.count ?? 0) + items.reduce(0) { $0 + $1.count }
        case .checklist(let current, let next, _, _): n += current.count + (next?.count ?? 0)
        case .step(_, _, let item): n += item.doText.count + (item.expect?.count ?? 0)
        case .sources(let domains, let checkedAt): n += domains.reduce(0) { $0 + $1.count } + checkedAt.count
        case .memory(let header, let fact, let meta): n += header.text.count + fact.count + (meta?.count ?? 0)
        case .working(let text), .looking(let text): n += text.count
        case .problem(_, let fact, let wayOut): n += fact.count + wayOut.count
        case .nonceTest(let code): n += code.count
        case .pairingCode(let code), .pairingApprove(let code): n += code.count
        case .fact(let value, let label, let p, _): n += value.count + label.count + (p?.text.count ?? 0)
        case .chart(let spec): n += spec.title.count + spec.takeaway.count
        case .choices(let prompt, let options, _): n += prompt.count + options.reduce(0) { $0 + $1.count }
        case .activity(let lines): n += lines.reduce(0) { $0 + $1.text.count }
        // Patch A2 X2 (exhaustive-switch addition only).
        case .picture(let caption, let source, _, _, _): n += caption.count + source.count
        }
        return n
    }
}

private extension LensDisplay.Payload {
    var isClear: Bool { if case .clear = self { return true }; return false }
    var isFrame: Bool { if case .frame = self { return true }; return false }
    var frameValue: LensFrame? { if case .frame(let f) = self { return f }; return nil }
}

private extension LensDisplay.Job {
    var frame: LensFrame? { payload.frameValue }
}
