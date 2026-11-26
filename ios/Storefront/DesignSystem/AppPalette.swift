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

    // MARK: Accent

    /// Text and glyphs of actions, selection, links, progress (the `AccentColor` asset).
    static let accent = Color.accentColor
    /// Background of filled buttons and selected chips. Separate from `accent` because white
    /// text on the dark-mode accent (#4F8DFF) is only 3.3:1; #2A66E8 gives 5.0:1.
    static let accentFill = dynamic(light: 0x0A47E6, dark: 0x2A66E8)
    /// Text on `accentFill`.
    static let onAccent = Color.white

    // MARK: Status (text and small glyphs only)

    /// «Готово к установке», check badge.
    static let positive = dynamic(light: 0x1E7B34, dark: 0x30D158)
    /// Error text, destructive actions.
    static let negative = dynamic(light: 0xC9261B, dark: 0xFF453A)
    /// Expiry banner icon.
    static let warning = dynamic(light: 0xB25000, dark: 0xFF9F0A)

    // MARK: Deprecated aliases (removed in package 6)

    /// Deprecated: use `surface`.
    static let elevated = surface
    /// Deprecated: use `surface`.
    static let card = surface
    /// Deprecated: use `fill`.
    static let ctaFill = fill
    /// Deprecated: use `positive`.
    static let success = positive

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
