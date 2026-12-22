// Phone design tokens (LENS_EXPERIENCE.md §11.1), shared by the app and the widget.
// Owner: P5. The lens has no colour; these are phone-only. State never depends on
// colour alone (§12): every state also has its word and glyph.

import SwiftUI
import UIKit

enum AsterPalette {
    static let bg = dynamic(light: 0xF4F2EC, dark: 0x121512)
    static let surface = dynamic(light: 0xFFFEFB, dark: 0x1B1F1B)
    static let ink = dynamic(light: 0x242C28, dark: 0xF4F7ED)
    /// Light 0x5F655B: 5.36:1 on bg and 5.95:1 on surface (WCAG AA for small text); dark
    /// 0x909B8D: 6.36:1 / 5.77:1.
    /// Increase Contrast: muted becomes ink and line becomes control (UI_SPEC §2.1).
    static let muted = dynamic(light: 0x5F655B, dark: 0x909B8D, highContrast: (0x242C28, 0xF4F7ED))
    static let line = dynamic(light: 0xDCDED4, dark: 0x293023, highContrast: (0x858A80, 0x6A7366))
    static let accent = dynamic(light: 0x355442, dark: 0xCCF798)
    static let accentSoft = dynamic(light: 0xD9E4CD, dark: 0x26301F)
    /// Fill of the one big button. Light: the accent. Dark: a deeper green instead of the lime
    /// accent, so a filled CTA doesn't outweigh everything else in dark mode (lime stays for
    /// text, tint and glyphs). Text on it is `onAccentFill`: light 0xF4F2EC on 0x355442 is
    /// 7.5:1; dark 0xF4F7ED on 0x3E5F2E is 6.7:1.
    static let accentFill = dynamic(light: 0x355442, dark: 0x3E5F2E)
    static let onAccentFill = dynamic(light: 0xF4F2EC, dark: 0xF4F7ED)
    static let degraded = dynamic(light: 0x8A6420, dark: 0xE0B25A)
    /// Only for the *failed* channel.
    static let failed = dynamic(light: 0xAF4D37, dark: 0xE07A62)
    /// Field borders, step-number rings, toggle rings (UI_SPEC §2.1): 3.16:1 / 3.73:1 on bg.
    static let control = dynamic(light: 0x858A80, dark: 0x6A7366)
    /// 1 px edge on the filled button, so the dark fill reads as a control (3:1 non-text).
    static let accentFillEdge = dynamic(light: 0x355442, dark: 0x5E8A46)

    private static func dynamic(light: UInt32, dark: UInt32, highContrast: (UInt32, UInt32)? = nil) -> Color {
        Color(UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            if let hc = highContrast, traits.accessibilityContrast == .high { return UIColor(rgb: isDark ? hc.1 : hc.0) }
            return UIColor(rgb: isDark ? dark : light)
        })
    }
}

enum AsterType {
    /// Iowan Old Style for the wordmark and the large state word; SF Pro elsewhere (§11.1).
    static func wordmark(_ size: CGFloat = 28) -> Font { .custom("Iowan Old Style", size: size, relativeTo: .title) }
    static func stateWord(_ size: CGFloat = 44) -> Font { .custom("Iowan Old Style", size: size, relativeTo: .largeTitle) }
}

extension UIColor {
    convenience init(rgb: UInt32) {
        self.init(red: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                  blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}
