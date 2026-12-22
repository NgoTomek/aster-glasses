// Live Activity / Dynamic Island / Lock Screen (UI_SPEC §6.12; LENS_EXPERIENCE.md §11.3).
// Owner: U (BIG_ROUND_PLAN §4).
//
// "✦ Listening · [Pause] [End]"; when the wearer paused the mic: "✦ Mic off · [Resume] [End]"
// (Resume opens the GLASSES mic, never the phone's). No conversation or something broken: the
// state word only, no buttons. It never shows answer content, notes or a result's topic; the
// lock screen shows the same, with no preview. The word is the lens rail word, from the same
// evidence; the glyph never carries state alone. Buttons run LiveActivityIntents in the app
// process. Whether this updates on a locked phone is not hardware-verified [HW H10].
// Build A: while a voice memo records, "✦ Recording 0:42 · [Stop recording]" (the timer is drawn
// by the system; Stop ends the memo, not the conversation).

import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

struct AsterLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AsterActivityAttributes.self) { context in
            LockScreenView(state: context.state)
                .padding(16)
                .activityBackgroundTint(AsterPalette.bg)
                .activitySystemActionForegroundColor(AsterPalette.ink)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    StateLabel(state: context.state)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 8) {
                        // Patch M4 (visuals-m4 SPEC §8.3): "Allow camera" while Aster could not ask Meta AI.
                        AsterCameraNoticeButton(state: context.state)
                        Buttons(state: context.state)
                    }
                }
            } compactLeading: {
                Image(systemName: AsterStateSymbol.name(for: context.state.stateWord))
                    .foregroundStyle(context.state.micOpen ? AsterPalette.accent : .secondary)
                    .accessibilityLabel(context.state.micOpen ? "Mic open" : "Mic closed")
            } compactTrailing: {
                Text(context.state.stateText).font(.caption2.weight(.semibold))
            } minimal: {
                Image(systemName: AsterStateSymbol.name(for: context.state.stateWord))
                    .foregroundStyle(context.state.micOpen ? AsterPalette.accent : .secondary)
                    .accessibilityLabel("Aster, \(context.state.stateText)")
            }
            .keylineTint(AsterPalette.accent)
        }
    }
}

private struct StateLabel: View {
    let state: AsterActivityAttributes.ContentState
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "sparkle").foregroundStyle(AsterPalette.accent).accessibilityHidden(true)
            Image(systemName: AsterStateSymbol.name(for: state.stateWord))
                .foregroundStyle(state.micOpen ? AsterPalette.accent : AsterPalette.muted)
                .accessibilityHidden(true)
            Text(state.stateText).font(.headline).foregroundStyle(AsterPalette.ink)
            if let since = state.recordingSince {
                // Build A: the memo's running time, drawn by the system (no updates needed).
                Text(timerInterval: since...Date.distantFuture, countsDown: false)
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(AsterPalette.muted)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Aster, \(state.stateText), mic \(state.micOpen ? "open" : "closed")")
    }
}

private struct LockScreenView: View {
    let state: AsterActivityAttributes.ContentState
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            StateLabel(state: state)
            // Patch M4 (visuals-m4 SPEC §8.3): opens Aster through asterpocket://allow-camera; nothing without a URL.
            AsterCameraNoticeButton(state: state)
            if state.glassesResume {
                // Patch A2 R4: the backup when Aster did not come back on the lens by itself.
                Button(intent: LiveActivityResumeGlassesIntent()) {
                    Label("Resume on glasses", systemImage: "eyeglasses").frame(maxWidth: .infinity)
                }
                .tint(AsterPalette.accent)
                .buttonStyle(.bordered)
                .font(.subheadline.weight(.semibold))
            }
            Buttons(state: state)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct Buttons: View {
    let state: AsterActivityAttributes.ContentState
    var body: some View {
        if state.controls == "stopMemo" {
            // Build A: Stop ends the memo only; the conversation goes on.
            Button(intent: LiveActivityStopMemoIntent()) {
                Text("Stop recording").frame(maxWidth: .infinity)
            }
            .tint(AsterPalette.accent)
            .buttonStyle(.bordered)
            .font(.subheadline.weight(.semibold))
        } else if state.controls != "none" {
            HStack(spacing: 10) {
                if state.controls == "pauseEnd" {
                    Button(intent: LiveActivityPauseIntent()) {
                        Text("Pause").frame(maxWidth: .infinity)
                    }
                    .tint(AsterPalette.accent)
                } else if state.talkOpensApp, let url = URL(string: "asterpocket://talk") {
                    // A released audio session cannot be retaken from the background [HW H10]:
                    // Resume opens Aster, which then opens the glasses mic.
                    Link(destination: url) {
                        Text("Resume").frame(maxWidth: .infinity)
                    }
                    .tint(AsterPalette.accent)
                } else {
                    Button(intent: LiveActivityTalkIntent()) {
                        Text("Resume").frame(maxWidth: .infinity)
                    }
                    .tint(AsterPalette.accent)
                }
                Button(intent: LiveActivityEndIntent()) {
                    Text("End").frame(minWidth: 56)
                }
                .tint(AsterPalette.failed)
            }
            .buttonStyle(.bordered)
            .font(.subheadline.weight(.semibold))
        }
    }
}

#Preview("Lock Screen", as: .content, using: AsterActivityAttributes(startedAt: .now)) {
    AsterLiveActivityWidget()
} contentStates: {
    AsterActivityAttributes.ContentState(stateWord: "listening", stateText: "Listening", micOpen: true,
                                         micRoute: "glasses mic", resultReadyTopic: nil, micOpenedAt: nil,
                                         controls: "pauseEnd")
    AsterActivityAttributes.ContentState(stateWord: "micOff", stateText: "Mic off", micOpen: false,
                                         micRoute: "glasses mic", resultReadyTopic: nil, micOpenedAt: nil,
                                         controls: "resumeEnd")
    AsterActivityAttributes.ContentState(stateWord: "offline", stateText: "Offline", micOpen: false,
                                         micRoute: "glasses mic", resultReadyTopic: nil, micOpenedAt: nil)
    AsterActivityAttributes.ContentState(stateWord: "recording", stateText: "Recording", micOpen: true,
                                         micRoute: "glasses mic", resultReadyTopic: nil, micOpenedAt: nil,
                                         controls: "stopMemo", recordingSince: .now.addingTimeInterval(-42))
}
