// First run: 5 steps + Done and the What happened? recovery (UI_SPEC §6.1-§6.6), glasses-only
// pairing on the phone (D4). Owner: U. Pure logic only: nothing here was tried with Meta's link
// or the founder's glasses.

import XCTest

final class SetupFlowTests: XCTestCase {
    private func page(_ step: SetupFlowStep, _ e: SetupEvidence = SetupEvidence(),
                      _ edit: (inout SetupFlowContext) -> Void = { _ in }) -> SetupPage {
        var c = SetupFlowContext()
        c.host = "aster.example"
        edit(&c)
        return SetupFlow.page(step, e, c)
    }

    func testFiveNumberedStepsThenDone() {
        XCTAssertEqual(SetupFlowStep.allCases, [.metaAI, .allow, .connect, .audio, .look, .done])
        XCTAssertEqual(SetupFlowStep.allow.header, "Step 2 of 5")
        XCTAssertEqual(SetupFlowStep.look.header, "Step 5 of 5")
        XCTAssertNil(SetupFlowStep.done.header)
        XCTAssertEqual(SetupFlowStep.look.title, "Look at your glasses")
        XCTAssertEqual(SetupFlowStep.audio.next, .look)
        XCTAssertEqual(SetupFlowStep.done.next, .done)
    }

    func testFirstOpenStepFollowsTheEvidence() {
        var e = SetupEvidence()
        XCTAssertEqual(SetupFlow.firstOpenStep(e, pairing: .idle), .metaAI)
        e.metaAIInstalled = true
        XCTAssertEqual(SetupFlow.firstOpenStep(e, pairing: .idle), .allow)
        e.registered = true
        XCTAssertEqual(SetupFlow.firstOpenStep(e, pairing: .idle), .connect)
        e.glassesConnected = true
        e.compatibilityFix = "Update your glasses in Meta AI."
        XCTAssertEqual(SetupFlow.firstOpenStep(e, pairing: .idle), .connect)
        e.compatibilityFix = nil
        XCTAssertEqual(SetupFlow.firstOpenStep(e, pairing: .idle), .audio)
        e.micGranted = true
        XCTAssertEqual(SetupFlow.firstOpenStep(e, pairing: .idle), .look)
        e.paired = true
        XCTAssertEqual(SetupFlow.firstOpenStep(e, pairing: .paired(since: Date())), .done)
    }

    func testEveryPageHasAtMostOnePrimaryAndOneTextAndThreeLines() {
        let phases: [PairingPhase] = [.idle, .starting, .codeOnLens(expiresIn: 48), .lensMissed(expiresIn: 40),
                                      .entered(expiresIn: 30), .approveMissed(expiresIn: 30), .approving, .paired(since: Date()), .expired, .declined,
                                      .offline, .pairAgain, .failed]
        for step in SetupFlowStep.allCases {
            for phase in phases {
                let p = page(step) { $0.pairing = phase }
                XCTAssertLessThanOrEqual(p.body.count, 3, "\(step)")
                if let primary = p.primary, let text = p.text { XCTAssertNotEqual(primary, text, "\(step) \(phase)") }
            }
        }
    }

    // MARK: Steps 1-2 and P2-R

    func testStepOneCannotDetectMetaAIAndOffersContinue() {
        let p = page(.metaAI)
        XCTAssertEqual(p.primary, .getMetaAI)
        XCTAssertEqual(p.text, .continueOn, "D11: no URL scheme, so the owner can go on")
        var e = SetupEvidence()
        e.registered = true
        XCTAssertEqual(page(.metaAI, e).primary, .continueOn)
        XCTAssertEqual(page(.metaAI, e).status, .ok("Meta AI is on this phone"))
    }

    func testStepTwoWaitsThenAsksWhatHappened() {
        var e = SetupEvidence()
        var p = page(.allow, e)
        XCTAssertEqual(p.primary, .openMetaAIToAllow)
        XCTAssertEqual(p.text, .whyNeeded)
        XCTAssertFalse(p.showRecovery)
        e.attempt = SetupAttempt(step: .allowInMetaAI, startedAt: 100)
        e.now = 110
        p = page(.allow, e)
        XCTAssertEqual(p.status, .waiting("Waiting for Meta AI\u{2026}"))
        XCTAssertEqual(p.text, .whatHappened, "the recovery is reachable even if detection misses")
        XCTAssertFalse(p.showRecovery)
        // Came back from the hand-off without the callback.
        p = page(.allow, e) { $0.registrationOutcome = .noCallbackOnReturn }
        XCTAssertTrue(p.showRecovery)
        // Or the 90 s window passed.
        e.now = 190
        XCTAssertEqual(SetupFlow.outcome(e, reported: nil), .timedOut)
        XCTAssertTrue(page(.allow, e).showRecovery)
        // The callback wins over everything.
        e.registered = true
        XCTAssertNil(SetupFlow.outcome(e, reported: .noCallbackOnReturn))
        XCTAssertEqual(page(.allow, e).status, .ok("Aster is allowed in Meta AI"))
        XCTAssertEqual(page(.allow, e).primary, .continueOn)
    }

    /// Review fix: the 90 s timeout opens What happened? by itself (the coordinator reports
    /// `.timedOut`, the page flags `showRecovery`), only on step 2 with nothing pushed yet.
    func testTimeoutOpensTheRecovery() {
        XCTAssertTrue(SetupFlow.opensRecovery(current: .allow, pathIsEmpty: true, outcome: .timedOut))
        XCTAssertTrue(SetupFlow.opensRecovery(current: .allow, pathIsEmpty: true, outcome: .noCallbackOnReturn))
        XCTAssertFalse(SetupFlow.opensRecovery(current: .allow, pathIsEmpty: false, outcome: .timedOut), "already open")
        XCTAssertFalse(SetupFlow.opensRecovery(current: .connect, pathIsEmpty: true, outcome: .timedOut))
        XCTAssertFalse(SetupFlow.opensRecovery(current: .allow, pathIsEmpty: true, outcome: nil))
        var e = SetupEvidence()
        e.attempt = SetupAttempt(step: .allowInMetaAI, startedAt: 0)
        e.now = 91
        XCTAssertTrue(page(.allow, e).showRecovery, "the page's own 90 s check (the view's backstop)")
    }

    func testRecoveryChoicesAndCopy() {
        XCTAssertEqual(MetaAIRecoveryChoice.allCases.map(\.row),
                       ["The meta.ai website opened", "Meta AI opened, but didn't ask", "Nothing opened"])
        XCTAssertEqual(MetaAIRecoveryChoice.websiteOpened.primary, .tryAgain)
        XCTAssertEqual(MetaAIRecoveryChoice.openedNoAsk.primary, .openMetaAI)
        XCTAssertEqual(MetaAIRecoveryChoice.openedNoAsk.text, .tryAgain)
        XCTAssertEqual(MetaAIRecoveryChoice.nothingOpened.text, .getMetaAI)
        XCTAssertTrue(MetaAIRecoveryChoice.websiteOpened.lines.joined().contains("Force-quit Meta AI"))
        XCTAssertFalse(MetaAIRecoveryChoice.websiteOpened.lines.joined().contains("Notes"),
                       "the Notes / Copy link step needs the registration link, which the SDK never exposes")
        XCTAssertFalse(MetaAIRecoveryCopy.showsStillStuck(failedTries: 1))
        XCTAssertTrue(MetaAIRecoveryCopy.showsStillStuck(failedTries: 2))
        for c in MetaAIRecoveryChoice.allCases {
            for t in c.lines + [c.title, c.row] {
                HomePresentationTests.assertClean(t)
                XCTAssertFalse(t.contains("://"), "never a URL")
                XCTAssertFalse(t.lowercased().contains("safari opened"), "never says which browser opened")
            }
        }
    }

    // MARK: Steps 3-4

    func testStepThreeConnects() {
        var e = SetupEvidence()
        XCTAssertEqual(page(.connect, e).primary, .connectGlasses)
        e.attempt = SetupAttempt(step: .glassesConnected, startedAt: 0)
        e.now = 5
        var p = page(.connect, e)
        XCTAssertEqual(p.status, .waiting("Looking for your glasses\u{2026}"))
        XCTAssertNil(p.primary, "no disabled placeholder button while waiting")
        e.now = 31
        p = page(.connect, e)
        XCTAssertEqual(p.primary, .tryAgain)
        guard case .problem(let text, _)? = p.status else { return XCTFail() }
        XCTAssertTrue(text.hasPrefix("Your glasses didn't connect."))
        e.glassesConnected = true
        XCTAssertEqual(page(.connect, e).status, .ok("Glasses connected"))
        e.compatibilityFix = "Update your glasses in Meta AI."
        XCTAssertEqual(page(.connect, e).primary, .updateInMetaAI)
    }

    func testStepFourIsGlassesAudioOnly() {
        var e = SetupEvidence()
        let p = page(.audio, e)
        XCTAssertEqual(p.body, ["iOS calls this Microphone. Aster uses it for your glasses' microphones only."])
        XCTAssertEqual(p.primary, .allowMicrophone)
        XCTAssertEqual(p.primary?.title, "Continue")
        e.micDenied = true
        XCTAssertEqual(page(.audio, e).primary, .openSettings)
        e.micDenied = false
        e.micGranted = true
        XCTAssertEqual(page(.audio, e).primary, .continueOn)
    }

    // MARK: Step 5 (D4: the code is only on the lens)

    func testLookAtYourGlassesNeverShowsTheCode() {
        let p = page(.look) { $0.pairing = .codeOnLens(expiresIn: 48) }
        XCTAssertEqual(p.body.count, 3)
        XCTAssertEqual(p.body[2], "Pinch Approve on your glasses.")
        XCTAssertEqual(p.host, "aster.example")
        XCTAssertEqual(p.meta, "The code changes in 0:48")
        XCTAssertEqual(p.status, .waiting("Waiting for your glasses\u{2026}"))
        XCTAssertEqual(p.primary, .openWebPage)
        XCTAssertEqual(p.text, .cantSeeCode)
        // No six-digit run anywhere on the page.
        let text = (p.body + [p.meta ?? ""]).joined(separator: " ")
        XCTAssertFalse(text.split { !$0.isNumber }.contains { $0.count >= 6 })
        XCTAssertFalse(SetupAction.allCases.contains { $0.title.lowercased() == "approve" }, "no phone Approve (D4)")
    }

    func testStepFiveStates() {
        XCTAssertEqual(page(.look) { $0.pairing = .lensMissed(expiresIn: 40) }.primary, .showCodeAgain)
        XCTAssertEqual(page(.look) { $0.pairing = .lensMissed(expiresIn: 40) }.status,
                       .problem(PairingCopy.lensMissed, .degraded))
        let expired = page(.look) { $0.pairing = .expired }
        XCTAssertEqual(expired.primary, .showNewCode)
        XCTAssertEqual(expired.status, .problem("That code expired. Tap Show a new code and look at your glasses again.", .degraded))
        let entered = page(.look) { $0.pairing = .entered(expiresIn: 30) }
        XCTAssertEqual(entered.status, .waiting("Code accepted. Now pinch Approve on your glasses."))
        XCTAssertNil(entered.primary, "the approval is a pinch on the lens")
        XCTAssertEqual(page(.look) { $0.pairing = .offline }.status,
                       .problem("You're offline. Pairing needs the internet on this phone.", .degraded))
        XCTAssertEqual(page(.look) { $0.pairing = .paired(since: Date()) }.primary, .continueOn)
        XCTAssertEqual(page(.look) { $0.pairing = .idle }.primary, .showCode)
    }

    func testPairingFailureCodesMapToPhases() {
        XCTAssertEqual(PairingPhase.failure(code: "pairing_expired"), .expired)
        XCTAssertEqual(PairingPhase.failure(code: "rejected"), .declined)
        XCTAssertEqual(PairingPhase.failure(code: "transport"), .offline)
        XCTAssertEqual(PairingPhase.failure(code: "pair_again"), .pairAgain)
        XCTAssertEqual(PairingPhase.failure(code: "keychain"), .failed)
    }

    // MARK: Done

    func testDoneSaysPutThePhoneAwayAndWhatToKnow() {
        let p = page(.done)
        XCTAssertEqual(SetupFlowStep.done.title, "You're set.")
        XCTAssertEqual(p.body, ["Talk to Aster on your glasses. You can put this phone away now."])
        XCTAssertEqual(p.primary, .done)
        XCTAssertEqual(p.text, .tryItOut)
        XCTAssertEqual(SetupFlow.beforeAroundPeople.count, 4)
        XCTAssertTrue(SetupFlow.beforeAroundPeople[0].contains("doesn't wake on its own"))
    }

    func testSetupCopyIsClean() {
        var all: [String] = SetupFlowStep.allCases.map(\.title) + SetupAction.allCases.map(\.title)
        all += SetupFlow.beforeAroundPeople + [SetupFlow.whyNeeded, MetaAIRecoveryCopy.title, MetaAIRecoveryCopy.body,
                                               MetaAIRecoveryCopy.stillStuck]
        for step in SetupFlowStep.allCases { all += page(step).body }
        all += SetupStep.allCases.flatMap { [$0.title, $0.instruction] }
        all += SetupGroup.allCases.flatMap { [$0.title, $0.subtitle] }
        all += SetupCopy.cantDoLines(noMicLight: .notRun, micWindow: .untilPause)
        for t in all { HomePresentationTests.assertClean(t) }
        XCTAssertFalse(all.joined().contains("24 hours"), "D5: no daily re-pair")
        XCTAssertFalse(all.joined().lowercased().contains("press talk"), "glasses only: no phone Talk")
    }
}
