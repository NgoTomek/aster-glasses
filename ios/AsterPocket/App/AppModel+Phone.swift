// AppModel phone experience: NowInput, phone controls, setup frames (P5; LENS_EXPERIENCE.md
// §11). Owner: U (BIG_ROUND_PLAN §4). Moved out of AppModel.swift by the coordinator
// (2026-10-01) without behaviour change; the Live Activity snapshot and voice-state hooks stay
// in the core file (owner R).

//
// Big round (U): `nowInput` also carries Home's evidence (Meta AI permission, glasses link,
// update fix, saved-notes count, monotonic now) and `pairingPhase` maps the pairing state for
// Step 5 without the code. Glasses only: "Start on glasses" is `talkFromPhone()`, which starts a
// conversation whose audio is the glasses' (the phone never offers its own mic).
//
// Build A (owner U; BUILD_A_PLAN §5 U): `nowInput` carries the voice memo phase (Home's
// "Recording · 0:42 · Stop" and "Memo saved"), `stopMemoFromPhone()` ends it, and
// `attachPhoneFeeds()` hooks the Live Activity to the memo and personal quiet (A14).

import Foundation
import UIKit

extension AppModel {
    /// A voice session exists (any state other than OFF / ENDED).
    var conversationLive: Bool { !isVoiceCold }

    /// The live conversation's mic route, else the one the next conversation will use.
    var micRouteName: String { sessionMicRoute ?? configuredMicRoute }

    /// "glasses mic" / "phone mic" / "earbud mic" / "glasses speech" for the configured route.
    var configuredMicRoute: String {
        switch settings.audioConfig {
        case .c1: return "glasses mic"
        case .c2: return "glasses speech"
        case .c4: return "probe route"
        case .c5: return "earbud mic"
        }
    }

    /// The exact fix when the glasses or this app need an update (setup row turns red, §4.4).
    var glassesCompatibilityFix: String? {
        if glassesNeedsFirmwareUpdate { return CompatibilityFixCopy.updateGlasses }
        if glassesNeedsAppUpdate { return CompatibilityFixCopy.updateGlassesApp }
        if glasses.needsSDKUpdate { return CompatibilityFixCopy.updateAster }
        return nil
    }

    var glassesConnected: Bool { glassesDevice?.link == "connected" || glassesStatus == .started }

    /// Privacy facts for the live memory path and backup (MEMORY_SPEC §12 step 10): the copy
    /// changes in the same change as the switch-over.
    var privacyFacts: PrivacyFacts {
        AsterPrivacyConfig.facts(historyRetention: settings.experience.historyRetention,
                                 memoryPath: vaultAuthoritative ? .vault : .legacyNotes, backup: vault.backup.mode)
    }

    /// City for the §8.6 context block (nil unless Location is City only and a fix exists).
    var nearCity: String? { location.city }

    /// Everything the Now screen needs, from the same evidence as the lens.
    var nowInput: NowInput {
        var i = NowInput()
        i.voice = conversation.voiceState
        i.micRoute = micRouteName
        i.lens = lensController.availability
        i.glassesConnected = glassesConnected
        i.micWindow = settings.experience.micWindow
        i.pausedOtherAudio = conversation.wearerAudioPaused
        i.resultReadyTopic = conversation.resultReadyTopic
        i.notice = conversation.notice
        i.glassesBattery = glassesDevice?.batteryLevel
        i.reminderDue = reminderDue
        i.reminderMinutes = settings.experience.untilPauseReminderMinutes
        let evidence = setup.evidence(now: SetupCoordinator.nowSeconds())
        i.setupIncomplete = !SetupChecklist.isComplete(SetupChecklist.rows(evidence))
        // Talk needs pairing AND the microphone (C2 uses the glasses' own speech, no phone mic).
        i.voiceReady = settings.audioConfig == .c2 ? evidence.paired : SetupChecklist.voiceReady(evidence)
        i.micDenied = evidence.micDenied
        i.micMissing = settings.audioConfig != .c2 && !evidence.micGranted
        i.paired = evidence.paired
        i.pairingExpired = needsRepair && !isPaired
        i.speakingWithMicClosed = conversation.speakingWithMicClosed
        i.offerFact = conversation.phoneOfferFact
        i.cantDoAcknowledged = evidence.cantDoAcknowledged
        i.quietRequested = settings.experience.quietMode
        i.quietInEffect = conversation.appliedQuiet
        i.lensCause = lensLossCause
        i.lensReconnecting = isReconnectingLens
        i.lensReconnectRefusal = lastReconnectRefusal
        i.connectStage = conversation.connectStage
        i.taskStatus = conversation.taskStatus
        i.tasks = conversation.tasks
        switch glassesRegistration {
        case .registered: i.metaAIAllowed = true
        case .available: i.metaAIAllowed = setup.stored.completed ? false : nil
        case .unavailable, .registering: i.metaAIAllowed = nil
        }
        i.glassesLinkLost = glassesDevice != nil && !glassesConnected
        // Patch M2 K5: 3+ link drops in 60 s ("Glasses Bluetooth unstable").
        i.glassesLinkUnstable = glasses.linkFlapping
        i.compatibilityFix = glassesCompatibilityFix
        i.now = SetupCoordinator.nowSeconds()
        i.savedNotesCount = isPaired ? memory.items.count : nil
        i.savedNotesLimit = memory.limit
        i.vaultNotesCount = vaultAuthoritative ? vault.records.count : nil
        i.offRecordAvailable = conversation.memoryOnVault
        i.offRecord = conversation.offRecord
        i.vaultBackedUp = vault.backup.mode == .iCloudKeychain || vault.backup.mode == .recoveryKey
        i.offerOldText = conversation.phoneOfferOldText
        i.historyDays = settings.experience.historyRetention.days
        // Build A: the voice memo (producer M). The change time is the Live Activity feed's.
        i.memoPhase = memo.phase
        i.memoPhaseChangedAt = liveActivity.memoPhaseChangedAt
        i.voiceMemosOn = settings.experience.voiceMemos
        return i
    }

    // MARK: Build A feeds (U)

    /// Hooks the Live Activity to the voice memo and personal quiet (A14). Idempotent; called once from
    /// AppModel's init after `endStaleActivities()`.
    func attachPhoneFeeds() {
        liveActivity.attach(memo: memo,
                            quiet: { [weak self] in self?.settings.experience.personalQuietActive ?? false },
                            refresh: { [weak self] in self?.refreshLiveActivity() })
    }

    /// Home "Stop" on the Recording row: ends the memo, never the conversation.
    func stopMemoFromPhone() { memo.stop(.phone) }

    /// Lock Screen "Stop recording" (Live Activity).
    func intentStopMemo() async { memo.stop(.phone) }

    /// Pairing for Step 5 and Settings, without the code (UI_SPEC §6.5, D4).
    var pairingPhase: PairingPhase {
        switch pairing {
        case .unpaired: return needsRepair ? .pairAgain : .idle
        case .starting: return .starting
        case .showingCode(let expiresIn, let lensShown): return lensShown ? .codeOnLens(expiresIn: expiresIn) : .lensMissed(expiresIn: expiresIn)
        case .awaitingApproval(_, let expiresIn):
            return pairingLensShown == false ? .approveMissed(expiresIn: expiresIn) : .entered(expiresIn: expiresIn)
        case .approving: return .approving
        case .paired(_, let pairedAt): return .paired(since: pairedAt)
        case .failed(let code, _): return PairingPhase.failure(code: code)
        }
    }

    /// When this phone was paired (nil while unpaired).
    var pairedSince: Date? { if case .paired(_, let at) = pairing { return at }; return nil }

    /// Step 5 "Show a new code": a fresh code on the lens.
    func showNewPairingCode() async {
        cancelPairing()
        await beginPairing()
    }

    /// The App Store page for Meta AI (Step 1, P2-R "Nothing opened"). A search link: no Meta
    /// AI app id is recorded in this project, so none is invented.
    func openMetaAIAppStore() {
        guard let url = URL(string: "itms-apps://search.itunes.apple.com/WebObjects/MZSearch.woa/wa/search?media=software&term=Meta%20AI")
        else { return }
        UIApplication.shared.open(url)
    }

    /// iOS Settings for Aster (microphone permission).
    func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    /// Home / Settings "Update in Meta AI": the exact update the glasses need, else Meta AI.
    func openUpdateInMetaAI() async {
        if glassesNeedsFirmwareUpdate { await openGlassesFirmwareUpdate(); return }
        if glassesNeedsAppUpdate { await openGlassesAppUpdate(); return }
        await openGlassesAppUpdate()
    }

    /// Turn latencies (end of speech → first audio, ms) for Diagnostics (§9.4).
    var turnLatenciesMs: [Double] { conversation.turns.compactMap(\.endOfSpeechToFirstAudioMs) }

    // MARK: Phone controls (every lens gesture also works here, §12)

    @discardableResult
    func talkFromPhone() async -> Bool {
        lastPhoneTalkTapNs = ProbeClock.monoNs()
        return await conversation.talk(source: .phoneApp)
    }

    /// Patch M4 wear fix: every phone pause names its trigger; a Pause tap within 1.5 s of the phone's own Talk
    /// (the same button, which just turned into "Pause mic") is ignored as a double tap.
    func pauseFromPhone(trigger: PhonePauseTrigger) {
        let since = lastPhoneTalkTapNs.map { ProbeClock.ms(from: $0, to: ProbeClock.monoNs()) / 1000 }
        if PhonePauseGuard.ignore(trigger, sinceTalkTap: since) {
            log.log("phone_pause_ignored", data: ["trigger": .string(trigger.rawValue),
                                                  "since_talk_s": since.map { .double($0) } ?? .null,
                                                  "state": .string(conversation.voiceState.logName)])
            return
        }
        conversation.pauseMic(cause: .phone, trigger: trigger.rawValue)
    }

    /// The Home screen's Stop. Quality 25 Oct r3 landing fix-up: the wearer's one Stop step (`wearerStop`), as a pinch: what
    /// Aster was about to say goes too, never the speech alone.
    func stopFromPhone() {
        noteStopRequested()
        conversation.wearerStop(source: .phone)
    }

    func dismissReminder() { reminderDue = false }

    func setLocationMode(_ mode: LocationMode) {
        settings.experience.location = mode
        if mode == .cityOnly { location.requestPermission() }
    }

    func setFact(_ fact: DeviceFact) { deviceFacts.set(fact) }

    // MARK: Setup frames (nonce test / self-test, outside a conversation)

    /// Sends a setup frame through LensController (it starts the display when no conversation
    /// holds it, §4.4). Returns Display.send success, NOT evidence the frame was seen (PM 2).
    func sendSetupFrame(_ frame: LensFrame) async -> Bool {
        guard lensAttached else { return false }
        return await lensController.presentSetupFrame(frame)
    }

    /// Clears the lens and gives the display back, unless a conversation now owns it.
    func finishSetupFrames() async {
        await lensController.endSelfTest()
    }

    func recordSelfTest(_ run: LensSelfTestRun) { lastSelfTest = run }
}
