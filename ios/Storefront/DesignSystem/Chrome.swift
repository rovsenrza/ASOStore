import SwiftUI

/// Where the app draws glass itself (redesign spec §2.8). Rule: glass belongs to the system's
/// chrome, never to content. The one exception is the floating install bar.
enum Chrome {
    /// `true` on iOS 26+ unless the DEBUG launch argument `-legacyChrome` is present (it lets a
    /// reviewer see the iOS 16-25 fallback on a simulator that runs iOS 26 or later).
    static var usesGlass: Bool {
        guard #available(iOS 26, *) else { return false }
        #if DEBUG
        return !ProcessInfo.processInfo.arguments.contains("-legacyChrome")
        #else
        return true
        #endif
    }
}

extension View {
    /// Background of a bar that floats over scrolling content (the app page's install bar): a
    /// Liquid Glass capsule on iOS 26+, a material capsule with a hairline and the `floating`
    /// shadow before that. The only place the app draws glass itself. Never `.interactive()`: that
    /// variant keeps a live touch-tracking refraction recomputing every frame, which made the
    /// feed judder.
    @ViewBuilder
    func floatingBarBackground() -> some View {
        if #available(iOS 26, *), Chrome.usesGlass {
            glassEffect(.regular, in: .capsule)
        } else {
            // Not `background(_:in:)`: on iOS 26+ that overload hands the capsule down as the
            // container shape, and content clipped with a container-relative shape (the install
            // bar's icon) turns into a circle.
            background { Capsule().fill(.regularMaterial) }
                .overlay(Capsule().strokeBorder(AppPalette.separator, lineWidth: 0.5))
                .floatingShadow()
        }
    }
}
