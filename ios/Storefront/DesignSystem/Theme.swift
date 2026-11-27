import SwiftUI

/// Corner radii (redesign spec §2.4). Every rounded rectangle is `.continuous`; every button
/// and chip is a capsule.
enum AppRadius {
    /// Category glyph tile, small thumbnails.
    static let small = 8.0
    /// Search field, banners, text fields.
    static let control = 12.0
    /// Cards, info blocks, screenshots, the featured card.
    static let card = 26.0

    /// App icons, always through `AppIconView`.
    static func icon(_ size: Double) -> Double {
        size * 0.2237
    }

    static func shape(_ radius: Double) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
    }
}

/// App icon sizes (redesign spec §2.5). No other sizes.
enum IconSize {
    /// Navigation bar title, account avatar.
    static let inline = 28.0
    /// Install bar, clone rows.
    static let small = 44.0
    /// Every list row.
    static let row = 60.0
    /// Vertical shelf cards.
    static let shelf = 76.0
    /// Featured card.
    static let hero = 88.0
    /// App page header.
    static let page = 112.0
}

/// The one shadow (redesign spec §2.6): the install bar's fallback on iOS 16-25.
enum AppShadow {
    static let floating = (color: Color.black.opacity(0.10), radius: 12.0, y: 4.0)
}

/// Type tokens (redesign spec §2.2). System font only; every size is a text style, so Dynamic
/// Type works everywhere. The screen title is `.navigationTitle` with a large display mode.
extension Font {
    /// Section headers on every screen.
    static var sectionTitle: Font { .system(.title2, design: .rounded).weight(.heavy) }
    /// Featured card name; the app page name uses `.title2.bold()`.
    static var cardTitle: Font { .system(.title, design: .rounded).weight(.heavy) }
    /// App name in rows and cards.
    static var rowTitle: Font { .system(.headline, design: .rounded).weight(.bold) }
    /// Descriptions, release notes (line spacing 3).
    static var bodyText: Font { .body }
    /// Subtitles, info rows, status lines.
    static var rowSubtitle: Font { .subheadline }
    /// Version/date line, footnotes, banner detail.
    static var meta: Font { .footnote }
    /// Facts strip labels, featured card eyebrow; apply `overlineStyle()` for the uppercasing.
    static var overline: Font { .caption2.weight(.semibold) }
    /// Compact capsule buttons, chips.
    static var buttonCompact: Font { .system(.subheadline, design: .rounded).weight(.heavy) }
    /// Full-width buttons.
    static var buttonLarge: Font { .system(.headline, design: .rounded).weight(.heavy) }
}

extension View {
    /// `overline` type: small, semibold, uppercased.
    func overlineStyle() -> some View {
        font(.overline).textCase(.uppercase)
    }

    /// The floating shadow, for the iOS 16-25 install bar.
    func floatingShadow() -> some View {
        shadow(color: AppShadow.floating.color, radius: AppShadow.floating.radius, y: AppShadow.floating.y)
    }
}
