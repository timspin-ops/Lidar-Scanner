import SwiftUI

/// Warm architectural Light Gallery palette & strict 2-font system (Editorial Serif + SF Pro).
enum GalleryTheme {
    // Surfaces & Ink
    static let canvas = Color(red: 0.965, green: 0.957, blue: 0.937)       // #F6F4EF Warm stone
    static let surface = Color.white                                       // #FFFFFF Crisp card
    static let surfaceMuted = Color(red: 0.929, green: 0.916, blue: 0.890) // #EDEAE3 Subtle mat
    static let ink = Color(red: 0.090, green: 0.086, blue: 0.078)          // #171614 Deep charcoal
    static let inkSecondary = Color(red: 0.369, green: 0.353, blue: 0.322) // #5E5A52 Muted taupe
    static let hairline = Color(red: 0.863, green: 0.843, blue: 0.800)     // #DCD7CC Fine border

    // Accents
    static let accent = Color(red: 0.722, green: 0.365, blue: 0.231)       // #B85D3B Gallery terracotta
    static let accentSoft = Color(red: 0.722, green: 0.365, blue: 0.231).opacity(0.12)
    static let sage = Color(red: 0.180, green: 0.435, blue: 0.369)         // #2E6F5E Architectural sage
    static let hudFill = Color(red: 0.975, green: 0.968, blue: 0.952).opacity(0.94)
    static let hudBorder = Color(red: 0.78, green: 0.75, blue: 0.70)

    // Strict 2-Font System: Title (Serif) & Body/Metric (SF Pro)
    static func title(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .serif)
    }

    static func body(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    static func metric(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .default).monospacedDigit()
    }
}
