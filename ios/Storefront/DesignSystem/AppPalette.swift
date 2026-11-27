import SwiftUI
import UIKit

/// Ru App Store colours (redesign spec §2.1). System semantic colours wherever the system has
/// one; the few brand and status colours are dynamic colours defined here.
///
/// One accent. Green, red and orange are status colours for text and small glyphs only; they
/// never fill a button. The only filled colour in the app is `accentFill`.
enum AppPalette {
    // MARK: Surfaces

    /// Every screen background: white, true black in dark mode.
    static let canvas = Color(.systemBackground)
    /// Cards, banners, info blocks.
    static let surface = Color(.secondarySystemBackground)
    /// Tinted buttons, chips, the search field, skeletons, the icon placeholder.
    static let fill = Color(.tertiarySystemFill)
    /// Hairlines and the icon border.
    static let separator = Color(.separator)
    /// Warm near-black for titles and numbers, never #000.
    static let ink = Color(.label)

    // MARK: Accent

    /// Text and glyphs of actions, selection, links, progress (the `AccentColor` asset).
    static let accent = Color(.systemBlue)
    /// Background of filled buttons and selected chips. Separate from `accent` because white
    /// text on the dark-mode accent (#4F8DFF) is only 3.3:1; #2A66E8 gives 5.0:1.
    static let accentFill = Color(.systemBlue)
    /// The logo's two blues: deep at the top, sky at the bottom.
    static let brandDeep = Color(red: 0x00 / 255, green: 0x5A / 255, blue: 0xF0 / 255)
    static let brandSky = Color(red: 0x36 / 255, green: 0xB4 / 255, blue: 0xF6 / 255)
    /// The logo's gradient, deep blue to sky: the featured cards and every filled button.
    static var brandGradient: LinearGradient {
        LinearGradient(colors: [brandDeep, brandSky], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    /// Text on `accentFill`.
    static let onAccent = Color.white

    // MARK: Status (text and small glyphs only)

    /// «Готово к установке», check badge.
    static let positive = dynamic(light: 0x1E7B34, dark: 0x30D158)
    /// Error text, destructive actions.
    static let negative = dynamic(light: 0xC9261B, dark: 0xFF453A)
    /// Expiry banner icon.
    static let warning = dynamic(light: 0xB25000, dark: 0xFF9F0A)

    /// The provider runs whenever SwiftUI resolves the colour, on any thread: the closure and its
    /// helpers must not be main-actor isolated (the target's default isolation would make them so).
    private nonisolated static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(UIColor { @Sendable traits in
            UIColor(rgb: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }
}

private extension UIColor {
    nonisolated convenience init(rgb: UInt32) {
        self.init(
            red: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1
        )
    }
}
