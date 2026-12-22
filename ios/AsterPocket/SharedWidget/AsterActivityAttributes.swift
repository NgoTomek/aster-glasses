// Live Activity model shared by the app and the widget extension
// (LENS_EXPERIENCE.md §11.3, §4.3, T3). Owner: P5.
//
// Compiled into BOTH targets (AsterPocket and AsterWidgetExtension). Keep it free of
// app-only types. The state word is the lens rail word, from the same evidence
// (ConversationController.voiceState via LiveActivityPolicy); the Live Activity is an
// authoritative mic indicator while the lens sleeps (§9.3). Whether it starts and updates
// on a locked phone is not hardware-verified [HW H10].

import ActivityKit
import Foundation
import SwiftUI

struct AsterActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable, Sendable {
        /// StateWord.rawValue (e.g. "listening", "micOff").
        var stateWord: String
        /// Display text ("Listening", "Mic off", ...).
        var stateText: String
        var micOpen: Bool
        /// "glasses mic" / "phone mic" / "earbud mic".
        var micRoute: String
        /// A late result is waiting (§5.10) — topic, or nil.
        var resultReadyTopic: String?
        /// When the mic opened (for "open 31 min" in Until-I-pause mode); nil when closed.
        var micOpenedAt: Date?
        /// Founder override D1: the mic stays open until the wearer pauses.
        var untilPause: Bool = false
        /// D1(d): Aster's audio session paused the wearer's own audio.
        var audioPaused: Bool = false
        /// Aster is talking: Stop is offered (T4), also with the mic closed.
        var asterSpeaking: Bool = false
        /// Talk opens the app (`asterpocket://talk`) instead of running in the background [HW H10].
        var talkOpensApp: Bool = false
        /// The buttons (UI_SPEC §6.12): "pauseEnd", "resumeEnd", "stopMemo" or "none" (`LiveActivityControls`).
        var controls: String = "none"
        /// Build A: a voice memo records since this time (the Lock Screen shows a running timer);
        /// nil = no memo. Never carries what was said.
        var recordingSince: Date? = nil
        /// Patch A2 R4: show "Resume on glasses" (no glasses session while the conversation runs).
        var glassesResume: Bool = false
        /// Patch M4 P5 (visuals-m4 SPEC §8.3): the "Allow camera" button opens this URL
        /// (`asterpocket://allow-camera`); nil = no button. Use `AsterCameraNoticeButton`.
        var cameraAllowURL: String? = nil
    }

    /// Fixed for the activity's life.
    var startedAt: Date
}

/// SF Symbol per state word, shared by the app and the widget so both draw the same glyph
/// (§2.5 glyphs translated to the phone; the word is always shown beside it, §12).
enum AsterStateSymbol {
    static func name(for stateWord: String) -> String {
        switch stateWord {
        case "connecting": return "antenna.radiowaves.left.and.right"
        case "listening": return "waveform"
        case "hearing": return "ellipsis.bubble"
        case "thinking": return "ellipsis"
        case "working": return "globe"
        case "looking": return "eye"
        case "speaking": return "speaker.wave.2"
        case "micOff": return "mic.slash"
        case "recording": return "record.circle"
        case "reconnecting": return "arrow.triangle.2.circlepath"
        case "offline": return "exclamationmark.triangle"
        default: return "circle"
        }
    }
}

/// Patch M4 P5 (visuals-m4 SPEC §8.3): the Lock Screen / expanded Dynamic Island "Allow camera" button while
/// Aster could not ask Meta AI (phone locked or Aster in the background). A `Link`: tapping it unlocks the
/// phone if needed and opens Aster through `asterpocket://allow-camera`; Aster then asks Meta AI once.
/// Draws nothing when the state carries no URL. Whether the Lock Screen link opens Aster is [HW] (test 19).
struct AsterCameraNoticeButton: View {
    let state: AsterActivityAttributes.ContentState
    static let title = "Allow camera"

    var body: some View {
        if let raw = state.cameraAllowURL, let url = URL(string: raw) {
            Link(destination: url) {
                Label(Self.title, systemImage: "camera")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.white.opacity(0.18)))
            }
            .accessibilityLabel("Allow Aster's camera")
        }
    }
}
