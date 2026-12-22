// First run: 5 steps + Done (UI_SPEC §6.1-§6.6). Owner: U (BIG_ROUND_PLAN §4; replaces the
// first-run checklist).
//
// 1 Meta AI ▸ 2 Allow Aster in Meta AI (▸ What happened?) ▸ 3 Connect glasses ▸ 4 Glasses audio ▸
// 5 Look at your glasses ▸ Done (+ Before you use Aster around people).
// - Every step: "Step n of 5" (text), title, at most 3 lines, one primary at the bottom and at
//   most one text button under it. Pages come from `SetupFlow.page` (pure, tested).
// - Step 2's hand-off recovery (P2-R) opens by itself when the app comes back from Meta AI
//   without the asterpocket:// callback, or after 90 s; the owner can also tap What happened?.
// - Step 5 never shows the code: it is on the lens only (D4). Approval is a pinch on the lens.
// - Nothing here was tested with the founder's glasses or Meta's link.

import SwiftUI
import UIKit

enum SetupRoute: Hashable {
    case whatHappened
    case recovery(MetaAIRecoveryChoice)
    case tryItOut
}

/// Lays out one setup page (plain values: previews need no glasses).
struct SetupStepScreen: View {
    let page: SetupPage
    var cantDoLines: [String] = []
    var onAction: (SetupAction) -> Void = { _ in }

    private var step: SetupFlowStep { page.step }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let header = step.header { StepHeader(text: header) }
                Text(step.title)
                    .font(step == .look || step == .done ? AsterType.stateWord(34) : .title2.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                content
                if let status = page.status { statusView(status) }
                if let meta = page.meta {
                    Text(meta).font(.footnote.monospacedDigit()).foregroundStyle(AsterPalette.muted)
                }
                if step == .done { beforeAroundPeople }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .safeAreaInset(edge: .bottom) { foot }
        .asterScreen()
    }

    @ViewBuilder private var content: some View {
        if step == .look, !page.body.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                NumberedSteps(steps: [page.body[0]])
                if let host = page.host {
                    VStack(alignment: .leading, spacing: 4) {
                        UrlChip(host: host)
                        Button(SetupAction.copyLink.title) { onAction(.copyLink) }
                            .buttonStyle(AsterTextButtonStyle())
                    }
                    .padding(.leading, 36)
                }
                NumberedSteps(steps: Array(page.body.dropFirst()), start: 2)
            }
        } else {
            ForEach(page.body, id: \.self) { line in
                Text(line).font(.body).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private func statusView(_ status: SetupPage.Status) -> some View {
        switch status {
        case .waiting(let text): WaitingDot(text: text)
        case .ok(let text): StatusText(text: text, ok: true)
        case .problem(let text, let tone): StatusText(text: text, tone: tone)
        }
    }

    private var beforeAroundPeople: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(SetupFlow.beforeAroundPeopleTitle).font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            ForEach(cantDoLines.isEmpty ? SetupFlow.beforeAroundPeople : cantDoLines, id: \.self) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\u{2022}").foregroundStyle(AsterPalette.muted).accessibilityHidden(true)
                    Text(line).fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout)
            }
        }
        .padding(.top, 8)
    }

    private var foot: some View {
        VStack(spacing: 4) {
            if let primary = page.primary {
                Button(primary.title) { onAction(primary) }
                    .buttonStyle(AsterPrimaryButtonStyle())
            }
            if let text = page.text {
                Button(text == .tryItOut ? text.title + " \u{203A}" : text.title) { onAction(text) }
                    .buttonStyle(AsterTextButtonStyle())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(AsterPalette.bg)
    }
}

/// P2-R: No answer from Meta AI yet (UI_SPEC §6.3).
struct WhatHappenedScreen: View {
    var failedTries = 0
    var onChoice: (MetaAIRecoveryChoice) -> Void = { _ in }
    var onTryAgain: () -> Void = {}

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(MetaAIRecoveryCopy.title).font(.title2.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(MetaAIRecoveryCopy.body).font(.body).fixedSize(horizontal: false, vertical: true)
                Text(MetaAIRecoveryCopy.listLabel).font(.footnote).foregroundStyle(AsterPalette.muted)
                VStack(spacing: 0) {
                    ForEach(MetaAIRecoveryChoice.allCases) { choice in
                        Button { onChoice(choice) } label: {
                            AsterRowLabel(title: choice.row, chevron: true).padding(.horizontal, 16).padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        if choice != MetaAIRecoveryChoice.allCases.last {
                            Divider().overlay(AsterPalette.line).padding(.leading, 16)
                        }
                    }
                }
                .background(AsterPalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                if MetaAIRecoveryCopy.showsStillStuck(failedTries: failedTries) {
                    Text(MetaAIRecoveryCopy.stillStuck).font(.footnote).foregroundStyle(AsterPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
        }
        .safeAreaInset(edge: .bottom) {
            Button(SetupAction.tryAgain.title, action: onTryAgain)
                .buttonStyle(AsterPrimaryButtonStyle())
                .padding(16)
                .background(AsterPalette.bg)
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .asterScreen()
    }
}

/// One answer page of What happened?.
struct RecoveryChoiceScreen: View {
    let choice: MetaAIRecoveryChoice
    var onAction: (SetupAction) -> Void = { _ in }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(choice.title).font(.title2.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if choice.numbered, let first = choice.lines.first {
                    Text(first).font(.body).fixedSize(horizontal: false, vertical: true)
                    NumberedSteps(steps: Array(choice.lines.dropFirst()))
                } else {
                    ForEach(choice.lines, id: \.self) { Text($0).font(.body).fixedSize(horizontal: false, vertical: true) }
                }
                Text(MetaAIRecoveryCopy.untested).font(.footnote).foregroundStyle(AsterPalette.muted)
            }
            .padding(16)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 4) {
                Button(choice.primary.title) { onAction(choice.primary) }.buttonStyle(AsterPrimaryButtonStyle())
                if let text = choice.text {
                    Button(text.title) { onAction(text) }.buttonStyle(AsterTextButtonStyle())
                }
            }
            .padding(16)
            .background(AsterPalette.bg)
        }
        .navigationBarTitleDisplayMode(.inline)
        .asterScreen()
    }
}

/// Binds the 5 steps to the app. First run is the root; from Home or Settings it is a sheet.
struct SetupFlowView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var setup: SetupCoordinator
    /// Where to start; nil = the first step without evidence.
    var start: SetupFlowStep? = nil
    /// First run: "Set up later" instead of Close.
    var isFirstRun = true
    var onClose: () -> Void = {}

    @State private var step: SetupFlowStep?
    @State private var path: [SetupRoute] = []
    @State private var showWhy = false
    @State private var showCantSee = false
    @State private var copied = false

    var body: some View {
        NavigationStack(path: $path) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let shown = page
                SetupStepScreen(page: shown, onAction: run)
                    // Backstop for the coordinator's 90 s timer: the page's own timeout check.
                    .onChange(of: shown.showRecovery) { _, show in
                        if show, SetupFlow.opensRecovery(current: current, pathIsEmpty: path.isEmpty, outcome: .timedOut) {
                            path = [.whatHappened]
                        }
                    }
            }
            .toolbar {
                if let previous = current.previous, current != .done {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Back") { step = previous }
                            .accessibilityHint("Goes to step \(previous.rawValue) of 5.")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(isFirstRun ? "Set up later" : "Close") {
                        if isFirstRun { setup.finishLater() }
                        onClose()
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: SetupRoute.self) { route in
                switch route {
                case .whatHappened:
                    WhatHappenedScreen(failedTries: setup.failedAllowTries,
                                       onChoice: { path.append(.recovery($0)) },
                                       onTryAgain: tryAllowAgain)
                case .recovery(let choice):
                    RecoveryChoiceScreen(choice: choice, onAction: run)
                case .tryItOut:
                    TryItOutView(setup: setup, conversation: model.conversation)
                }
            }
        }
        .tint(AsterPalette.accent)
        .onAppear {
            setup.refreshMicPermission()
            if step == nil { step = start ?? SetupFlow.firstOpenStep(evidence, pairing: model.pairingPhase) }
            startPairingIfNeeded()
        }
        .onChange(of: step) { _, _ in startPairingIfNeeded() }
        .onChange(of: model.pairingPhase) { _, phase in
            if case .paired = phase, current == .look { step = .done }
        }
        .onChange(of: setup.registrationOutcome) { _, outcome in
            if SetupFlow.opensRecovery(current: current, pathIsEmpty: path.isEmpty, outcome: outcome) { path = [.whatHappened] }
        }
        .sheet(isPresented: $showWhy) {
            InfoSheet(title: SetupFlow.whyNeededTitle, text: SetupFlow.whyNeeded, close: { showWhy = false })
        }
        .sheet(isPresented: $showCantSee) {
            InfoSheet(title: PairingCopy.cantSeeTitle, text: PairingCopy.cantSeeBody,
                      primary: SetupAction.showNewCode.title,
                      onPrimary: { showCantSee = false; Task { await model.showNewPairingCode() } },
                      close: { showCantSee = false })
        }
    }

    private var current: SetupFlowStep { step ?? .metaAI }

    private var evidence: SetupEvidence { setup.evidence(now: SetupCoordinator.nowSeconds()) }

    private var page: SetupPage {
        var context = SetupFlowContext()
        context.registrationOutcome = setup.registrationOutcome
        context.failedAllowTries = setup.failedAllowTries
        context.pairing = model.pairingPhase
        context.host = PairingCopy.host(AppModel.companionURL)
        return SetupFlow.page(current, evidence, context)
    }

    /// Step 5 asks the glasses for a code as soon as it opens (UI_SPEC §6.5).
    private func startPairingIfNeeded() {
        guard current == .look else { return }
        switch model.pairingPhase {
        case .idle, .pairAgain: Task { await model.beginPairing() }
        default: break
        }
    }

    private func tryAllowAgain() {
        path = []
        setup.beginAllowInMetaAI()
    }

    private func run(_ action: SetupAction) {
        switch action {
        case .getMetaAI, .appStore: model.openMetaAIAppStore()
        case .continueOn: step = current.next
        case .openMetaAIToAllow: setup.beginAllowInMetaAI()
        case .whyNeeded: showWhy = true
        case .whatHappened: path = [.whatHappened]
        case .connectGlasses, .tryAgain:
            if current == .allow || !path.isEmpty { tryAllowAgain(); return }
            setup.begin(.glassesConnected)
            Task { await model.connectGlasses() }
        case .updateInMetaAI: Task { await model.openUpdateInMetaAI() }
        case .allowMicrophone:
            Task {
                await setup.requestMicrophone()
                if setup.micPermission == .granted { step = current.next }
            }
        case .openSettings: model.openSystemSettings()
        case .openWebPage: UIApplication.shared.open(AppModel.companionURL)
        case .copyLink: UIPasteboard.general.url = AppModel.companionURL
        case .showCode, .showNewCode: Task { await model.showNewPairingCode() }
        case .showCodeAgain: Task { await model.reshowPairingOnLens() }
        case .cantSeeCode: showCantSee = true
        case .done:
            setup.finishFirstRun()
            onClose()
        case .tryItOut: path.append(.tryItOut)
        case .openMetaAI:
            setup.clearRegistrationOutcome()
            setup.openMetaAIApp()
        }
    }
}

/// A short explanation sheet with an optional action (Why does Aster need this?, Can't see a code?).
struct InfoSheet: View {
    let title: String
    let text: String
    var primary: String? = nil
    var onPrimary: () -> Void = {}
    var close: () -> Void = {}

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(text).font(.body).fixedSize(horizontal: false, vertical: true)
                    if let primary {
                        Button(primary, action: onPrimary).buttonStyle(AsterPrimaryButtonStyle())
                    }
                }
                .padding(16)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", action: close) } }
            .asterScreen()
        }
        .presentationDetents([.medium, .large])
    }
}

#Preview("Step 2 · waiting") {
    var e = SetupEvidence()
    e.attempt = SetupAttempt(step: .allowInMetaAI, startedAt: 0)
    e.now = 5
    return NavigationStack { SetupStepScreen(page: SetupFlow.page(.allow, e, SetupFlowContext())) }
}

#Preview("Step 5 · look at your glasses") {
    var c = SetupFlowContext()
    c.pairing = .codeOnLens(expiresIn: 48)
    c.host = "aster.example"
    return NavigationStack { SetupStepScreen(page: SetupFlow.page(.look, SetupEvidence(), c)) }
}

#Preview("Done") {
    NavigationStack { SetupStepScreen(page: SetupFlow.page(.done, SetupEvidence(), SetupFlowContext())) }
}

#Preview("What happened?") {
    NavigationStack { WhatHappenedScreen(failedTries: 2) }
}
