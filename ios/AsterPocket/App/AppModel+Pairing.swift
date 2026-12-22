// AppModel pairing (owner G, BIG_ROUND_PLAN §4, §5 G task 4; D4, D5). Glasses-only pairing:
//
// - The code is shown ONLY on the lens (`PairingLensFrames`), with the web page host. The phone
//   says "Look at your glasses" (U's step 5) and never shows, publishes or logs the code.
//   `PairingState` carries no code; `AppModel.pairingCode` is never published; frame ids carry
//   an opaque attempt token, not the code (frame ids are logged).
// - Approval is a pinch on Approve on the lens (`LensContent.pairingApprove`). There is no
//   phone Approve: `approvePairing` is private to the lens-tap path.
// - The rules (stale frame ids, once-only answer, expiry, re-show on lens attach) live in the
//   pure `PairingFlow`; this file only performs its effects.
// - Persistent pairing (D5): the phone stores and schedules no expiry. No 24 h notice, no
//   expiry timer. Only a server `401 device_disconnected` leads to "Pair again"
//   (`deviceAuthInvalid`, unchanged).
//
// None of this is tested on glasses (BIG_ROUND_PLAN §8: code legible, Approve reachable with one
// pinch, frame clears after approval).

import Foundation
import UIKit
import UserNotifications

extension AppModel {
    var isPaired: Bool { if case .paired = pairing { return true }; return false }

    /// This phone was paired before and needs a new pairing (the server invalidated it). Screens
    /// then say "Pair again", never a first-run line. The phone keeps no expiry (D5): only the
    /// server's `device_disconnected` leads here.
    var needsRepair: Bool {
        if case .failed(code: "pair_again", _) = pairing { return true }
        return false
    }

    /// The pure flow (never published: it holds the code).
    private(set) var pairingFlow: PairingFlow {
        get { pairingFlowState }
        set { pairingFlowState = newValue }
    }

    /// The current pairing frame went up on the lens (nil before the first send result). For the
    /// phone's "Your lens didn't show the code" line in both the code and the approve stage.
    var pairingLensShown: Bool? { pairingFlow.lensShown }

    private var pairingNow: Double { Double(ProbeClock.monoNs()) / 1_000_000_000 }

    // MARK: Public API (phone)

    /// Show a code on the lens. "Show a new code" = `cancelPairing()` then `beginPairing()`.
    func beginPairing() async {
        guard !pairingFlow.isInProgress else { return }
        drivePairing(.begin)
        guard case .starting = pairingFlow.phase else { return }
        pairingTask?.cancel()
        pairingTask = nil
        let api = self.api
        do {
            let start = try await api.pairStart()
            guard case .starting = pairingFlow.phase else { return } // cancelled meanwhile
            pairingSecret = start.secret
            pairingCode = start.code
            log.log("pair_code_shown", data: ["expires_in": .int(start.expiresIn)])
            drivePairing(.started(code: start.code, attempt: PairingLensFrames.newAttempt(), expiresIn: start.expiresIn,
                                  now: pairingNow))
            guard pairingFlow.isPolling else { return }
            pairingTask = Task { [weak self] in await self?.pollPairing(secret: start.secret, api: api) }
            ensureGlassesSessionForPairing()
        } catch {
            drivePairing(.startFailed(code: Self.pairingErrorCode(error)))
        }
    }

    /// "Show code again": re-sends the current pairing frame (the code, or Approve · Decline).
    func reshowPairingOnLens() async {
        drivePairing(.lensAttached)
    }

    func cancelPairing() {
        pairingTask?.cancel()
        pairingTask = nil
        let wasActive = pairingFlow.phase != .idle
        drivePairing(.cancel)
        pairingSecret = nil
        pairingCode = nil
        if wasActive { log.log("pair_cancelled") }
        refreshPairingFromStore()
        Task { await self.clearPairingFromLens() }
    }

    func forgetDevice() {
        if conversationLive { conversation.end(cause: .userPhone) }
        // Unpair on the server too (best effort, review fix): otherwise the forgotten device stays
        // valid for up to 30 days and keeps one of the workspace's 5 device slots. The Keychain is
        // cleared whatever the server says.
        if let device = tokenStore.load() {
            let api = self.api
            Task { await api.unpair(device) }
        }
        tokenStore.clear()
        pairing = .unpaired
        clearLegacyPairingExpiry()
        log.log("pair_forgotten")
    }

    func deviceAuthInvalid() {
        tokenStore.clear()
        pairing = .failed(code: "pair_again", message: PairingFlow.failureMessage(code: "pair_again"))
        log.log("pair_invalidated")
    }

    /// Re-reads the Keychain. Never claims an expiry (D5). While a pairing is in progress the
    /// published state stays the flow's.
    func refreshPairingFromStore() {
        clearLegacyPairingExpiry()
        guard !pairingFlow.isInProgress else { return }
        if let device = tokenStore.load(), device.baseURL == api.baseURL.absoluteString {
            pairing = .paired(deviceId: device.deviceId, pairedAt: device.pairedAt)
        } else if case .failed(code: "pair_again", _) = pairing {
            // Keep "Pair again" until a new pairing replaces it.
        } else {
            pairing = .unpaired
        }
    }

    static let pairingFrameIdPrefix = PairingLensFrames.idPrefix

    // MARK: Lens taps

    /// A lens click on a pairing frame. Returns true when the click belonged to pairing (it then
    /// never reaches the conversation). Only the current approve frame's Approve / Decline counts,
    /// once (`PairingFlow`); a stale frame's click is swallowed and ignored.
    func handlePairingLensTap(_ action: LensAction, frameId: String) -> Bool {
        guard PairingLensFrames.isPairingFrameId(frameId) else { return false }
        let effects = drivePairing(.lensTap(action, frameId: frameId, now: pairingNow))
        if !effects.contains(where: { if case .approve = $0 { return true }; return false }) {
            log.log("pair_lens_tap_ignored", data: ["action": .string(action.rawValue)])
        }
        return true
    }

    // MARK: Flow driver

    /// Feeds the pure flow, publishes the phone view of it and performs its effects.
    @discardableResult
    private func drivePairing(_ input: PairingFlow.Input) -> [PairingFlow.Effect] {
        var flow = pairingFlow
        let before = flow.phase
        let effects = flow.handle(input)
        pairingFlow = flow
        if flow.phase != before || flow.isInProgress { publishPairing(flow) }
        if !flow.isInProgress {
            pairingTask?.cancel()
            pairingTask = nil
            pairingSecret = nil
            pairingCode = nil
        }
        for effect in effects {
            switch effect {
            case .show(let stage):
                Task { await self.showPairingFrame(stage) }
            case .clearLens:
                Task { await self.clearPairingFromLens() }
            case .approve(let approved):
                // Stop polling first: the answer's own reply carries the result.
                pairingTask?.cancel()
                pairingTask = nil
                Task { await self.approvePairing(approved) }
            }
        }
        return effects
    }

    /// Maps the flow onto the frozen `PairingState` (never the code).
    private func publishPairing(_ flow: PairingFlow) {
        switch flow.view(now: pairingNow) {
        case .idle:
            refreshPairingFromStore()
        case .starting:
            pairing = .starting
        case .showingCode(let expiresIn, let lensShown):
            pairing = .showingCode(expiresIn: expiresIn, lensShown: lensShown)
        case .awaitingApproval(let assistant, let expiresIn, _):
            pairing = .awaitingApproval(assistant: assistant, expiresIn: expiresIn)
        case .approving:
            pairing = .approving
        case .paired:
            if let device = tokenStore.load(), device.baseURL == api.baseURL.absoluteString {
                pairing = .paired(deviceId: device.deviceId, pairedAt: device.pairedAt)
                handsDevicePaired()   // Aster's machine: a pump stopped by a repair code runs again
            } else {
                pairing = .failed(code: "keychain", message: PairingFlow.failureMessage(code: "keychain"))
            }
        case .failed(let code):
            pairing = .failed(code: code, message: PairingFlow.failureMessage(code: code))
            log.log("pair_failed", data: ["code": .string(code)])
        }
    }

    private func pollPairing(secret: String, api: AsterAPI) async {
        var transportFailures = 0
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, pairingSecret == secret else { return }
            drivePairing(.tick(now: pairingNow))
            guard pairingFlow.isPolling else { return }
            do {
                let status = try await api.pairPoll(secret: secret)
                guard !Task.isCancelled, pairingSecret == secret else { return }
                transportFailures = 0
                switch status {
                case .waiting(let expiresIn):
                    drivePairing(.poll(.waiting(expiresIn: expiresIn), now: pairingNow))
                case .awaitingApproval(let assistant, let expiresIn):
                    drivePairing(.poll(.awaitingApproval(assistant: assistant, expiresIn: expiresIn), now: pairingNow))
                case .paired(let device):
                    // Completed already (e.g. a lost approve response): AsterAPI stored the token.
                    log.log("pair_approved", data: ["assistant": .bool(device.assistant), "via": "poll"])
                    drivePairing(.poll(.paired, now: pairingNow))
                case .rejected:
                    log.log("pair_rejected", data: ["via": "poll"])
                    drivePairing(.poll(.rejected, now: pairingNow))
                }
            } catch let error as AsterAPIError where error.status == 0 && error.code != "cancelled" {
                transportFailures += 1
                if transportFailures >= 5 { drivePairing(.pollFailed(code: error.code)) }
            } catch {
                guard !Task.isCancelled, pairingSecret == secret else { return }
                drivePairing(.pollFailed(code: Self.pairingErrorCode(error)))
            }
            guard pairingFlow.isPolling else { return }
        }
    }

    /// The wearer's answer, from a pinch on the lens only. Approving stores the device token in
    /// the Keychain (AsterAPI).
    private func approvePairing(_ approved: Bool) async {
        guard let secret = pairingSecret else {
            drivePairing(.approveResult(.failed(code: "unexpected")))
            return
        }
        log.log("pair_answered_on_lens", data: ["approved": .bool(approved)])
        let name = PairingDeviceName.make(phoneName: UIDevice.current.name, pairedOn: Date())
        do {
            let status = try await api.pairApprove(secret: secret, approved: approved, store: true, name: name)
            switch status {
            case .paired(let device):
                log.log("pair_approved", data: ["assistant": .bool(device.assistant), "via": "lens"])
                drivePairing(.approveResult(.paired))
            case .rejected:
                log.log("pair_rejected", data: ["via": "lens"])
                drivePairing(.approveResult(.rejected))
            case .waiting, .awaitingApproval:
                drivePairing(.approveResult(.failed(code: "unexpected")))
            }
        } catch let error as AsterAPIError where PairingFlow.approveMayHaveLanded(status: error.status, code: error.code) {
            // The answer may have reached the server with its reply lost: the server keeps a
            // "paired" receipt for 60 s. Ask for it before failing (review fix).
            let recovered = await recoverLostApprove(secret: secret, approved: approved, name: name)
            log.log("pair_approve_recovery", data: ["code": .string(error.code), "recovered": .bool(recovered != nil)])
            drivePairing(.approveResult(recovered ?? .failed(code: error.code)))
        } catch {
            drivePairing(.approveResult(.failed(code: Self.pairingErrorCode(error))))
        }
    }

    /// Polls the pairing receipt a few times (`PairingFlow.approveRecoveryDelays`). `.paired`
    /// stores the token (AsterAPI.pairPoll). If the server is still waiting for the answer, the
    /// answer is sent once more. nil: no definite outcome (the caller fails with the original code).
    private func recoverLostApprove(secret: String, approved: Bool, name: String) async -> PairingFlow.ApproveResult? {
        var resent = false
        for delay in PairingFlow.approveRecoveryDelays {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard pairingSecret == secret, case .approving = pairingFlow.phase else { return nil }
            do {
                var status = try await api.pairPoll(secret: secret)
                if case .awaitingApproval = status, !resent {
                    resent = true
                    status = try await api.pairApprove(secret: secret, approved: approved, store: true, name: name)
                }
                switch status {
                case .paired(let device):
                    log.log("pair_approved", data: ["assistant": .bool(device.assistant), "via": "receipt"])
                    return .paired
                case .rejected:
                    return .rejected
                case .waiting, .awaitingApproval:
                    continue
                }
            } catch let error as AsterAPIError where PairingFlow.approveMayHaveLanded(status: error.status, code: error.code) {
                continue
            } catch {
                return nil
            }
        }
        return nil
    }

    private static func pairingErrorCode(_ error: Error) -> String {
        (error as? AsterAPIError)?.code ?? "error"
    }

    // MARK: Lens

    /// Sends the flow's current pairing frame (a setup frame; never during a conversation).
    private func showPairingFrame(_ stage: PairingLensStage) async {
        guard let code = pairingCode, let attempt = pairingFlow.attempt, pairingFlow.lensStage == stage else { return }
        let frame = PairingLensFrames.frame(stage, code: code, host: Self.companionURL.host ?? "", attempt: attempt)
        guard lensAttached, !conversationLive else {
            drivePairing(.lensSent(frameId: frame.id, ok: false))
            return
        }
        let ok = await lensController.presentSetupFrame(frame)
        if ok { pairingOnLens = true }
        log.log("pair_lens_frame", data: ["stage": .string(stage.rawValue), "ok": .bool(ok)])
        // The flow may have moved on while the frame was going up: never leave a stale code there.
        guard pairingFlow.expectedFrameId != nil else {
            await clearPairingFromLens()
            return
        }
        drivePairing(.lensSent(frameId: frame.id, ok: ok))
        // A failed send leaves nothing to clear later: give the display back now.
        if !ok && !pairingOnLens { await lensController.endSelfTest() }
    }

    /// The code can only appear on the lens: with no glasses session, ask for one (a deliberate
    /// act, like Connect; the session policy's safety rules still apply). The lens attach that
    /// follows re-shows the current pairing frame (`attachCapabilitiesBody`).
    private func ensureGlassesSessionForPairing() {
        guard !lensAttached, glassesRegistration == .registered,
              glasses.deviceSession == nil || glasses.sessionIsDead else { return }
        log.log("pair_glasses_session_requested")
        let glasses = self.glasses
        Task { @MainActor in _ = await glasses.requestCreate(.connect) }
    }

    func clearPairingFromLens() async {
        guard pairingOnLens, pairingFlow.expectedFrameId == nil else { return }
        pairingOnLens = false
        await lensController.endSelfTest()
    }

    /// Older builds scheduled a "Re-pair needed soon" notice and an expiry timer (24 h pairing).
    /// Both are gone (D5); cancel any left behind.
    private func clearLegacyPairingExpiry() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.legacyPairingNotificationId])
    }

    /// The notification id older builds used for the 24 h expiry notice.
    private static let legacyPairingNotificationId = "aster.pairing.expiry"
}
