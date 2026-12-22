// Shared phone UI pieces (LENS_EXPERIENCE.md §11.1 tokens, §12 accessibility; UI_SPEC §2, §3).
// Owner: U (BIG_ROUND_PLAN §4).
//
// - Colours only from AsterPalette; fonts are Dynamic Type text styles (Iowan Old Style for
//   the wordmark and the large state word, SF Pro elsewhere).
// - State never depends on colour alone: every banner has a glyph and words, every state
//   has its word (§12).

import SwiftUI

// MARK: - Glyphs

extension LensGlyph {
    /// Phone-side SF Symbol for a lens glyph (mirror and banners only).
    var sfSymbol: String {
        switch self {
        case .speechBubble: return "bubble.left"
        case .threeDotSpeechBubble: return "ellipsis.bubble"
        case .threeDotsHorizontal: return "ellipsis"
        case .speakerWithTwoArcs: return "speaker.wave.2"
        case .speechBubbleOff: return "mic.slash"
        case .twoArrowsClockwise: return "arrow.triangle.2.circlepath"
        case .iCircle: return "info.circle"
        case .x: return "xmark"
        case .arrowULeft: return "arrow.uturn.left"
        case .globeWesternHemisphere: return "globe.americas"
        case .pencil: return "pencil"
        case .checkmarkCircle: return "checkmark.circle"
        case .checkmark: return "checkmark"
        case .starFilled: return "star.fill"
        case .starOutline: return "star"
        case .exclamationTriangle: return "exclamationmark.triangle"
        case .exclamationCircle: return "exclamationmark.circle"
        case .twoLinesParallel: return "pause"
        case .arrowRight: return "arrow.right"
        case .caretDown: return "chevron.down"
        case .eye: return "eye"
        case .speakerOff: return "speaker.slash"
        }
    }
}

extension NoteChannel {
    var sfSymbol: String {
        switch self {
        case .failed: return "exclamationmark.triangle.fill"
        case .degraded: return "exclamationmark.circle.fill"
        default: return "info.circle"
        }
    }

    var tint: Color {
        switch self {
        case .failed: return AsterPalette.failed
        case .degraded: return AsterPalette.degraded
        default: return AsterPalette.accent
        }
    }

    /// Spoken prefix for VoiceOver (state is never colour-only).
    var accessibilityPrefix: String {
        switch self {
        case .failed: return "Problem"
        case .degraded: return "Warning"
        default: return "Note"
        }
    }
}

// MARK: - Wordmark

struct AsterWordmark: View {
    var body: some View {
        HStack(spacing: 4) {
            Text("aster").font(AsterType.wordmark(22)).foregroundStyle(AsterPalette.ink)
            Image(systemName: "sparkle").font(.footnote).foregroundStyle(AsterPalette.accent)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Aster")
        .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Surfaces

struct AsterSurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AsterPalette.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(AsterPalette.line, lineWidth: 1))
    }
}

extension View {
    func asterSurface() -> some View { modifier(AsterSurface()) }

    /// Screen background for every phone screen.
    func asterScreen() -> some View {
        background(AsterPalette.bg.ignoresSafeArea())
            .tint(AsterPalette.accent)
            .foregroundStyle(AsterPalette.ink)
    }
}

// MARK: - Buttons

/// The one filled button per screen (UI_SPEC §3 PrimaryButton): full width, ≥ 52 pt, radius 12,
/// a 1 px `accentFillEdge` (dark mode). A custom style gets no automatic disabled look: it reads
/// `isEnabled` itself. `filled: false` is the quiet outline used where a screen already has its
/// filled button.
struct AsterPrimaryButtonStyle: ButtonStyle {
    var filled = true
    func makeBody(configuration: Configuration) -> some View {
        PrimaryBody(configuration: configuration, filled: filled)
    }

    private struct PrimaryBody: View {
        let configuration: Configuration
        let filled: Bool
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            // Grows with Dynamic Type and wraps at word boundaries only.
            configuration.label
                .font(.headline)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 52)
                .foregroundStyle(!isEnabled ? AsterPalette.muted : filled ? AsterPalette.onAccentFill : AsterPalette.accent)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(!isEnabled ? AsterPalette.line : filled ? AsterPalette.accentFill : AsterPalette.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(filled ? AsterPalette.accentFillEdge : AsterPalette.control, lineWidth: 1)
                )
                .opacity(configuration.isPressed ? 0.8 : 1)
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

/// A text button (UI_SPEC §3 TextButton): accent text, 44 pt hit area, never filled.
struct AsterTextButtonStyle: ButtonStyle {
    var role: NoteChannel = .info
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.medium))
            .multilineTextAlignment(.center)
            .foregroundStyle(role == .failed ? AsterPalette.failed : AsterPalette.accent)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

// MARK: - Banner

/// A non-default state, with glyph, words and at most one action (§11.3, §5.11).
/// The action sits beside the text when both fit on one line; otherwise (long text, or
/// accessibility text sizes) it moves under the text, so a button label never wraps mid-word.
struct AsterBannerView: View {
    let channel: NoteChannel
    let text: String
    var actionTitle: String?
    var action: (() -> Void)?

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if let actionTitle, let action {
                if typeSize.isAccessibilitySize || text.count > 34 {
                    VStack(alignment: .leading, spacing: 10) {
                        message
                        actionButton(actionTitle, action)
                    }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            message
                            Spacer(minLength: 8)
                            actionButton(actionTitle, action)
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            message
                            actionButton(actionTitle, action)
                        }
                    }
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 0) { message; Spacer(minLength: 0) }
            }
        }
        .padding(14)
        .background(channel.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(channel.tint.opacity(0.35), lineWidth: 1))
        // The text and the action stay separate elements, so VoiceOver reads the message and
        // then names the button (its title says what a double-tap does).
        .accessibilityElement(children: .contain)
    }

    private var message: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: channel.sfSymbol)
                .foregroundStyle(channel.tint)
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("\(channel.accessibilityPrefix): \(text)")
        }
    }

    private func actionButton(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.callout.weight(.semibold))
            .lineLimit(1)
            .fixedSize()
            .frame(minHeight: 44)
            .foregroundStyle(channel == .info || channel == .status ? AsterPalette.accent : channel.tint)
    }
}

// MARK: - Big round components (UI_SPEC §3)

/// "Step 2 of 5" (text, read by VoiceOver; no dots).
struct StepHeader: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(AsterPalette.muted)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A waiting dot plus words: 3 breaths, then solid (UI_SPEC §2.4). Reduce Motion: solid from the
/// start; the words carry the state.
struct WaitingDot: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(AsterPalette.accent)
                .frame(width: 8, height: 8)
                .opacity(dim ? 0.35 : 1)
                .accessibilityHidden(true)
                .onAppear {
                    guard !reduceMotion else { return }
                    withAnimation(.easeInOut(duration: 0.8).repeatCount(6, autoreverses: true)) { dim = true }
                    // 3 breaths (6 half-cycles) then solid.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4.9) { withAnimation(.easeOut(duration: 0.2)) { dim = false } }
                }
            Text(text)
                .font(.callout)
                .foregroundStyle(AsterPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

/// A status line with its glyph (✓ ok, △ degraded, ✕ failed): never colour alone.
struct StatusText: View {
    let text: String
    var tone: HomeTone = .normal
    var ok = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if ok {
                Text("\u{2713}").foregroundStyle(AsterPalette.accent).accessibilityHidden(true)
            } else if let g = tone.glyph {
                Text(g).foregroundStyle(color).accessibilityHidden(true)
            }
            Text(text)
                .foregroundStyle(ok || tone == .normal ? AsterPalette.ink : color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(prefix + text)
    }

    private var color: Color { tone == .failed ? AsterPalette.failed : tone == .degraded ? AsterPalette.degraded : AsterPalette.ink }
    private var prefix: String { ok ? "Done: " : tone == .failed ? "Problem: " : tone == .degraded ? "Warning: " : "" }
}

/// The web address: never wraps mid-word; steps down to fit, then takes its own line.
struct UrlChip: View {
    let host: String
    var body: some View {
        Text(host)
            .font(.callout.monospaced())
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .textSelection(.enabled)
            .accessibilityLabel("Web address \(host)")
    }
}

/// A numbered list of short steps (pairing, How to fix).
struct NumberedSteps: View {
    let steps: [String]
    /// The number of the first step (a list continued after an inline element).
    var start = 1
    @ScaledMetric(relativeTo: .body) private var ring: CGFloat = 24

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("\(index + start)")
                        .font(.footnote.weight(.semibold).monospacedDigit())
                        .frame(minWidth: ring, minHeight: ring)
                        .overlay(Circle().stroke(AsterPalette.control, lineWidth: 1))
                        .accessibilityHidden(true)
                    Text(step)
                        .font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Step \(index + start). \(step)")
                }
            }
        }
    }
}

/// A grouped row: label, optional value and a "lives in" line; the value stacks under the label at
/// accessibility sizes (never truncated).
struct AsterRowLabel: View {
    let title: String
    var value: String?
    var livesIn: String?
    var chevron = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body).foregroundStyle(AsterPalette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let livesIn {
                    Text(livesIn).font(.footnote).foregroundStyle(AsterPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
            if let value {
                Text(value).font(.body.monospacedDigit()).foregroundStyle(AsterPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if chevron && !typeSize.isAccessibilitySize {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(AsterPalette.control).accessibilityHidden(true)
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Time

enum AsterTime {
    static func clock(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }
}
