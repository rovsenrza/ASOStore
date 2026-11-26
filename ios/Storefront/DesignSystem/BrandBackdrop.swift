import SwiftUI

/// Compatibility shim (redesign spec §3.12): the blue glow behind every tab is gone, so the
/// backdrop draws nothing. Screens that still place it keep building; package 6 deletes this
/// file together with the glass helpers below.
struct BrandBackdrop: View {
    var body: some View {
        Color.clear
            .accessibilityHidden(true)
    }
}

// Deprecated glass helpers, kept so screens that have not migrated keep compiling. They draw the
// opaque equivalent: glass belongs to the system's chrome, never to content (spec §2.8). Replace
// with `AppPalette` tokens or `CapsuleButtonStyle`; package 6 removes them.
extension View {
    /// Deprecated: opaque `fill` capsule.
    func glassCapsule() -> some View {
        background(AppPalette.fill, in: Capsule())
    }

    /// Deprecated: capsule in `tint`. Green never fills a button (spec §2.1), so the status greens
    /// become `accentFill`.
    func glassCapsule(tint: Color) -> some View {
        background(tint == AppPalette.positive ? AppPalette.accentFill : tint, in: Capsule())
    }

    /// Deprecated: opaque `fill` circle.
    func glassCircle() -> some View {
        background(AppPalette.fill, in: Circle())
    }

    /// Deprecated: opaque `surface` card.
    func glassCard(cornerRadius: CGFloat = AppRadius.card) -> some View {
        background(AppPalette.surface, in: AppRadius.shape(cornerRadius))
    }
}
