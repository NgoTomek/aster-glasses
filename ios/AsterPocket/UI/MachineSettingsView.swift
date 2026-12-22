// Settings › Personal › Aster's machine, and pairing a machine (docs/wave2/cloud-bridge-design.md §1.8, §5.8, §5.9, §7;
// decisions CB2, CB12; wave-2 build plan step P9).
//
// - MachineSettingsScreen takes HandsPresentation.settingsRows' plain values: the master switch (`flagHands`, off in
//   the build: he turns it on himself when he pairs the machine), the machine's status and versions, Pair, Resume while
//   stopped, the three options (say results out loud, check live prices on the machine, notify me on the phone) and
//   Forget this machine (asked first).
// - Pairing happens on the phone (CB12): he types the code the machine's terminal shows, checks the machine's name and
//   its four words against the terminal, then taps Approve. Notifications are asked for once, with Aster in front, at
//   the pairing. Cancel (or closing the sheet on the words) declines the code on the server.
// Nothing here has run against aster-api with the lane, the machine, the phone or the glasses.

import SwiftUI

struct MachineSettingsActions {
    var toggle: (HandsSettingsToggle, Bool) -> Void = { _, _ in }
    /// Pair (the binding view opens the pairing sheet), Resume, and Forget once he confirmed it.
    var action: (HandsSettingsAction) -> Void = { _ in }
}

struct MachineSettingsScreen: View {
    let rows: [HandsSettingsRow]
    var forgetMessage = HandsPresentation.forgetMessage(nil)
    /// A step that failed (Forget): what to tell him.
    var message: String?
    var actions = MachineSettingsActions()
    @State private var confirmForget = false

    var body: some View {
        Form {
            if let message {
                Section {
                    StatusText(text: message, tone: .degraded)
                }
            }
            Section {
                ForEach(Array(group(.main).enumerated()), id: \.offset) { _, row in rowView(row) }
            } footer: {
                let notes = group(.notes).compactMap { row -> String? in
                    if case .note(let text) = row { return text }
                    return nil
                }
                if !notes.isEmpty { Text(notes.joined(separator: " ")) }
            }
            if !group(.machine).isEmpty {
                Section {
                    ForEach(Array(group(.machine).enumerated()), id: \.offset) { _, row in rowView(row) }
                }
            }
            if !group(.options).isEmpty {
                Section {
                    ForEach(Array(group(.options).enumerated()), id: \.offset) { _, row in rowView(row) }
                }
            }
            if !group(.forget).isEmpty {
                Section {
                    ForEach(Array(group(.forget).enumerated()), id: \.offset) { _, row in rowView(row) }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle(HandsPresentation.machineTitle)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(HandsPresentation.forgetTitle, isPresented: $confirmForget, titleVisibility: .visible) {
            Button(HandsPresentation.forgetButton, role: .destructive) { actions.action(.forget) }
        } message: {
            Text(forgetMessage)
        }
    }

    /// The rows in four groups, each kept in HandsPresentation's order: the switch (with its notes under it), the
    /// machine (status, Resume, Pair), the options, Forget.
    private enum Group { case main, notes, machine, options, forget }

    private func group(_ group: Group) -> [HandsSettingsRow] {
        rows.filter { row in
            switch row {
            case .toggle(.machine, _, _): return group == .main
            case .toggle: return group == .options
            case .note: return group == .notes
            case .status: return group == .machine
            case .action(.forget, _, _): return group == .forget
            case .action: return group == .machine
            }
        }
    }

    @ViewBuilder private func rowView(_ row: HandsSettingsRow) -> some View {
        switch row {
        case .toggle(let kind, let title, let on):
            Toggle(title, isOn: Binding(get: { on }, set: { actions.toggle(kind, $0) }))
        case .status(let title, let lines):
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body)
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(AsterPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
        case .action(let kind, let title, let destructive):
            if kind == .forget {
                Button(title, role: .destructive) { confirmForget = true }
                    .foregroundStyle(AsterPalette.failed)
            } else {
                Button(title, role: destructive ? .destructive : nil) { actions.action(kind) }
            }
        case .note(let text):
            Text(text).font(.footnote).foregroundStyle(AsterPalette.muted)
        }
    }
}

// MARK: - Pairing (CB12: on the phone)

/// The pairing sheet's steps: the code, checking it, the machine's name and words to check, pairing.
enum PairMachineStep: Equatable {
    case code(error: String?)
    case checking
    case confirm(HandsPairingScreen)
    case approving(HandsPairingScreen)
}

struct PairMachineScreen: View {
    let step: PairMachineStep
    @Binding var code: String
    var next: () -> Void = {}
    var approve: () -> Void = {}
    var cancel: () -> Void = {}
    @FocusState private var codeFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                switch step {
                case .code(let error): codeStep(error)
                case .checking: WaitingDot(text: HandsPresentation.pairChecking)
                case .confirm(let screen): wordsStep(screen, busy: false)
                case .approving(let screen): wordsStep(screen, busy: true)
                }
            }
            .padding(16)
        }
        .asterScreen()
        .navigationTitle(HandsPresentation.pairTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) } }
    }

    private func codeStep(_ error: String?) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(HandsPresentation.pairCodePrompt)
                .font(.callout)
                .foregroundStyle(AsterPalette.muted)
                .fixedSize(horizontal: false, vertical: true)
            TextField("000 000", text: $code)
                .keyboardType(.numberPad)
                .font(.title2.monospacedDigit())
                .padding(12)
                .background(AsterPalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AsterPalette.control, lineWidth: 1))
                .focused($codeFocused)
                .accessibilityLabel("Pairing code")
            if let error { StatusText(text: error, tone: .degraded) }
            Button(HandsPresentation.pairNext, action: next)
                .buttonStyle(AsterPrimaryButtonStyle())
                .disabled(HandsPresentation.pairCode(code) == nil)
        }
        .onAppear { codeFocused = true }
    }

    private func wordsStep(_ screen: HandsPairingScreen, busy: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(screen.name).font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                if let line = screen.machineLine, !line.isEmpty {
                    Text(line).font(.footnote).foregroundStyle(AsterPalette.muted)
                }
            }
            Text(screen.wordsLine)
                .font(AsterType.stateWord(30))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Words: \(screen.words.joined(separator: ", "))")
            Text(screen.check).font(.callout).foregroundStyle(AsterPalette.muted).fixedSize(horizontal: false, vertical: true)
            if let warning = screen.replaceWarning { StatusText(text: warning, tone: .degraded) }
            if busy { WaitingDot(text: HandsPresentation.pairApproving) }
            Button(screen.approve, action: approve).buttonStyle(AsterPrimaryButtonStyle()).disabled(busy)
            Button(screen.cancel, action: cancel).buttonStyle(AsterTextButtonStyle()).disabled(busy)
        }
    }
}

// MARK: - Bound to the app

/// Binds MachineSettingsScreen to the settings and the coordinator. The pump runs while it shows (crit S20).
struct MachineSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var hands: HandsCoordinator
    @ObservedObject var store: HandsStore
    @State private var pairing = false
    @State private var message: String?

    var body: some View {
        MachineSettingsScreen(rows: hands.settingsRows, forgetMessage: HandsPresentation.forgetMessage(store.state.machine),
                              message: message, actions: actions)
            .sheet(isPresented: $pairing) { PairMachineView(hands: hands) }
            .onAppear { hands.machineScreenVisible = true }
            .onDisappear { hands.machineScreenVisible = false }
    }

    private var actions: MachineSettingsActions {
        let model = self.model
        let hands = self.hands
        return MachineSettingsActions(toggle: { kind, on in
            switch kind {
            case .machine: model.settings.experience.flagHands = on
            case .speakResults: model.settings.experience.handsSpeakResults = on
            case .autoLive: model.settings.experience.flagHandsAutoLive = on
            case .phoneNotices: model.settings.experience.handsPhoneNotices = on
            }
        }, action: { kind in
            message = nil
            switch kind {
            case .pair: pairing = true
            case .resume: hands.resumeFromPhone()
            case .forget: Task { message = await hands.forgetMachine() }
            }
        })
    }
}

/// The pairing sheet bound to the coordinator: claim, check the words, Approve. Closing the sheet on the words declines
/// the code (so the machine's terminal hears no); a failure goes back to the code with its reason.
struct PairMachineView: View {
    @ObservedObject var hands: HandsCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var step = PairMachineStep.code(error: nil)

    var body: some View {
        NavigationStack {
            PairMachineScreen(step: step, code: $code, next: next, approve: approve, cancel: cancel)
        }
        .interactiveDismissDisabled(busy)
        .onDisappear { if case .confirm = step { decline() } }
    }

    private var busy: Bool {
        switch step {
        case .checking, .approving: return true
        case .code, .confirm: return false
        }
    }

    private func next() {
        let typed = code
        step = .checking
        Task {
            switch await hands.pairClaim(code: typed) {
            case .claimed(let claim): step = .confirm(HandsPresentation.pairing(claim))
            case .failed(let why): step = .code(error: why)
            case .paired: step = .code(error: nil)
            }
        }
    }

    private func approve() {
        guard case .confirm(let screen) = step else { return }
        step = .approving(screen)
        let typed = code
        Task {
            switch await hands.pairApprove(code: typed) {
            case .paired:
                step = .code(error: nil)
                dismiss()
            case .failed(let why): step = .code(error: why)
            case .claimed: step = .code(error: nil)
            }
        }
    }

    private func cancel() {
        if case .confirm = step { decline() }
        step = .code(error: nil)
        dismiss()
    }

    private func decline() {
        let typed = code
        Task { await hands.pairDecline(code: typed) }
    }
}

#Preview("Aster's machine") {
    NavigationStack {
        MachineSettingsScreen(rows: HandsPresentation.settingsRows(
            HandsSettingsInput(switchOn: true, laneMissing: false, machine: .never, halted: false, speakResults: true,
                               autoLive: true, phoneNotices: true), clock: HandsLensClock()))
    }
}

#Preview("Pair a machine") {
    NavigationStack {
        PairMachineScreen(step: .confirm(HandsPresentation.pairing(HandsPairClaimReply(
            name: "aster-machine", runtime: "openclaw", version: "1.0.0", words: "maple river candle north",
            replaces: nil, expiresIn: 600))), code: .constant("482913"))
    }
}
