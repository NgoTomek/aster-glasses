// Try it out (optional). Owner: U (BIG_ROUND_PLAN §4).
//
// First run moved to SetupFlowView (UI_SPEC §6.1-§6.6). The optional checks of the old
// checklist live here, reached from Done › Try it out and Settings › Help › Try it out:
// Test the lens (passes only on the nonce card's "I see it" click), Test your voice, Try
// stopping Aster and Nearby answers. Rows come from `SetupChecklist` (one live row per track,
// evidence only; "sent" never passes a row). Voice never waits for the lens test.

import SwiftUI

struct SetupRowModel: Identifiable, Equatable {
    var id: SetupStep { step }
    let step: SetupStep
    let status: SetupRowStatus
}

struct TryItOutInfo: Equatable {
    var lensTestCode: String?
    var stopNote: String?
    /// The mic is open (a voice / stop test started a conversation): the screen shows the state
    /// word and Pause, so it never has an open mic without a visible control.
    var micOpen = false
    var stateWord = ""
    var glassesNeedsFirmwareUpdate = false
    var glassesNeedsAppUpdate = false
    var micDenied = false
}

struct TryItOutScreen: View {
    let rows: [SetupRowModel]
    let info: TryItOutInfo
    var onFix: (SetupStep) -> Void = { _ in }
    var onSkip: (SetupStep) -> Void = { _ in }
    var onStop: () -> Void = {}
    var onPause: () -> Void = {}

    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title3) private var iconColumn: CGFloat = 26

    private var tuples: [(SetupStep, SetupRowStatus)] { rows.map { ($0.step, $0.status) } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(SetupGroup.tryItOut.subtitle)
                    .font(.callout).foregroundStyle(AsterPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if info.micOpen { micRow }
                VStack(spacing: 0) {
                    ForEach(rows) { row in
                        rowView(row)
                        if row.id != rows.last?.id { Divider().overlay(AsterPalette.line) }
                    }
                }
                .asterSurface()
                quickWays
            }
            .padding(16)
        }
        .asterScreen()
        .navigationTitle("Try it out")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// An open mic is always visible with its control (T1/T3 on the phone).
    private var micRow: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(info.stateWord.isEmpty ? "Mic open" : info.stateWord).font(.headline)
                Text("Aster's glasses mic is open").font(.footnote).foregroundStyle(AsterPalette.muted)
            }
            Spacer(minLength: 8)
            Button("Pause mic", action: onPause).buttonStyle(AsterTextButtonStyle())
        }
        .asterSurface()
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func rowView(_ row: SetupRowModel) -> some View {
        let live = SetupChecklist.isLive(row.status)
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            statusIcon(row.status)
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.step.title).font(live ? .headline : .body)
                        .foregroundStyle(row.status == .pending ? AsterPalette.muted : AsterPalette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    if case .passed(let detail?) = row.status {
                        Text(detail).font(.footnote).foregroundStyle(AsterPalette.muted)
                    }
                    if case .skipped = row.status {
                        Text("Skipped. You can do this later.").font(.footnote).foregroundStyle(AsterPalette.degraded)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(row.step.title), \(statusWord(row.status))")
                if live { liveBody(row) }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 12)
    }

    @ViewBuilder private func liveBody(_ row: SetupRowModel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(row.step.instruction).font(.callout).fixedSize(horizontal: false, vertical: true)
            switch row.status {
            case .failed(let fix): StatusText(text: fix, tone: .failed)
            case .timedOut(let advice): StatusText(text: advice, tone: .degraded)
            default: EmptyView()
            }
            if row.step == .testLens, let code = info.lensTestCode, row.status == .checking {
                Text("Look for \u{201C}Lens test \(code)\u{201D} and pinch \u{201C}I see it\u{201D}.")
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if row.step == .testStopping {
                if row.status == .checking {
                    Button("Stop talking", action: onStop).buttonStyle(AsterTextButtonStyle())
                }
                if let note = info.stopNote { StatusText(text: note, tone: .degraded) }
            }
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(spacing: 20))
            layout {
                if let title = SetupChecklist.buttonTitle(step: row.step, status: row.status,
                                                          needsFirmwareUpdate: info.glassesNeedsFirmwareUpdate,
                                                          needsAppUpdate: info.glassesNeedsAppUpdate, micDenied: info.micDenied) {
                    Button(title) { onFix(row.step) }.buttonStyle(AsterTextButtonStyle())
                } else if row.status == .checking {
                    WaitingDot(text: "Checking\u{2026}")
                }
                if row.step.skippable {
                    Button(row.step == .nearbyAnswers ? "Skip" : "Skip for now") { onSkip(row.step) }
                        .buttonStyle(AsterTextButtonStyle())
                }
            }
        }
    }

    /// Starting Aster without opening the app (§6.4).
    private var quickWays: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Quick ways to start").font(.subheadline.weight(.semibold))
            Text("Add the \u{201C}Talk to Aster\u{201D} shortcut to the Action Button (Settings \u{203A} Action Button), or to Back Tap (Settings \u{203A} Accessibility \u{203A} Touch \u{203A} Back Tap). It starts the conversation on your glasses.")
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            if let url = URL(string: "shortcuts://") {
                Link("Open Shortcuts", destination: url).buttonStyle(AsterTextButtonStyle())
            }
        }
        .asterSurface()
    }

    @ViewBuilder private func statusIcon(_ status: SetupRowStatus) -> some View {
        Group {
            switch status {
            case .passed: Image(systemName: "checkmark.circle.fill").foregroundStyle(AsterPalette.accent)
            case .active: Image(systemName: "arrow.right.circle").foregroundStyle(AsterPalette.accent)
            case .checking: Image(systemName: "circle.dotted").foregroundStyle(AsterPalette.accent)
            case .failed: Image(systemName: "xmark.circle").foregroundStyle(AsterPalette.failed)
            case .timedOut: Image(systemName: "clock.badge.exclamationmark").foregroundStyle(AsterPalette.degraded)
            case .skipped: Image(systemName: "minus.circle").foregroundStyle(AsterPalette.degraded)
            case .pending: Image(systemName: "circle").foregroundStyle(AsterPalette.control)
            }
        }
        .font(.title3)
        .frame(width: iconColumn)
        .accessibilityHidden(true)
    }

    private func statusWord(_ s: SetupRowStatus) -> String {
        switch s {
        case .passed: return "done"
        case .active: return "ready to try"
        case .checking: return "checking"
        case .failed: return "needs a fix"
        case .timedOut: return "timed out"
        case .skipped: return "skipped"
        case .pending: return "not yet"
        }
    }
}

/// Binds TryItOutScreen to the app. A 1 s timeline re-evaluates timeouts while an attempt runs.
struct TryItOutView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var setup: SetupCoordinator
    @ObservedObject var conversation: ConversationController

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let rows = setup.rows()
                .filter { $0.0.group == .tryItOut }
                .map { SetupRowModel(step: $0.0, status: $0.1) }
            TryItOutScreen(rows: rows, info: info, onFix: fix, onSkip: skip,
                           onStop: { model.stopFromPhone() },
                           onPause: { model.pauseFromPhone(trigger: .tryItOut) })
        }
        .onAppear { setup.refreshMicPermission() }
    }

    private var info: TryItOutInfo {
        TryItOutInfo(lensTestCode: setup.lensTestCode, stopNote: setup.stopTestNote,
                     micOpen: conversation.voiceState.micOpen,
                     stateWord: conversation.voiceState.stateWord?.text ?? "",
                     glassesNeedsFirmwareUpdate: model.glassesNeedsFirmwareUpdate,
                     glassesNeedsAppUpdate: model.glassesNeedsAppUpdate,
                     micDenied: setup.micPermission == .denied)
    }

    private func fix(_ step: SetupStep) {
        switch step {
        case .testLens:
            setup.clearAttempt(step)
            Task { await setup.runLensTest() }
        case .testVoice:
            Task { await setup.runVoiceTest() }
        case .testStopping:
            Task { await setup.beginStopTest() }
        case .nearbyAnswers:
            setup.decideLocation(allow: true)
        default:
            break
        }
    }

    private func skip(_ step: SetupStep) {
        switch step {
        case .testLens: setup.skipLensTest()
        case .nearbyAnswers: setup.decideLocation(allow: false)
        default: break
        }
    }
}
