// Settings › Glasses & pairing › Start from the glasses (docs/BUILD_B_PLAN.md §2.3 G1, G2, G5;
// docs/GLASSES_START.md). Owner: G.
//
// Two ways to start Aster without the phone: "Hey Meta, start Aster" (DAT voice invocation,
// experimental; works only after the founder's Developer Center approval, F-B1) and Pinch Talk on the
// lens while the app runs (`flagLensIdleStart`). The words come from `GlassesStartCopy`; the voice
// line never claims an unconfigured phrase (gap K4). Nothing here is hardware-verified [HW H15, H12].

import SwiftUI

struct GlassesStartSettingsScreen: View {
    @Binding var experience: ExperienceSettings
    let voiceListening: Bool

    private var state: VoiceInvocationPolicy.SetupState {
        VoiceInvocationPolicy.setupState(enabled: experience.flagVoiceInvocation,
                                         configured: experience.voiceInvocationConfigured,
                                         streamRunning: voiceListening)
    }

    var body: some View {
        Form {
            Section {
                Toggle(GlassesStartCopy.voiceToggle, isOn: $experience.flagVoiceInvocation)
                if experience.flagVoiceInvocation {
                    Toggle(GlassesStartCopy.configuredToggle, isOn: $experience.voiceInvocationConfigured)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text(GlassesStartCopy.voiceStatus(state))
                    if experience.flagVoiceInvocation && !experience.voiceInvocationConfigured {
                        Text(GlassesStartCopy.developerCenterSteps)
                    }
                }
            }
            Section {
                Toggle(GlassesStartCopy.pinchToggle, isOn: $experience.flagLensIdleStart)
            } footer: {
                Text(GlassesStartCopy.pinchStatus)
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle(GlassesStartCopy.screenTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

#Preview("Start from the glasses") {
    struct Host: View {
        @State var e = ExperienceSettings()
        var body: some View {
            NavigationStack { GlassesStartSettingsScreen(experience: $e, voiceListening: false) }
        }
    }
    return Host()
}
