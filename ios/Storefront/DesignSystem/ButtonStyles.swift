import SwiftUI

/// The two looks of every custom button in the app (redesign spec §3.1), one shape (capsule):
/// **tinted** is `fill` with `accent` text, **filled** is `accentFill` with `onAccent` text.
/// `.destructive` is `fill` with `negative` text.
///
/// Compact: visual height 32, 16 pt side padding, 92 pt minimum width, 44 pt hit height.
/// Large: full width, 50 pt minimum height.
struct CapsuleButtonStyle: ButtonStyle {
    enum Kind { case tinted, filled, destructive }
    enum Size { case compact, large }

    var kind: Kind = .tinted
    var size: Size = .compact
    /// Overrides the label colour (the muted «Ожидание», «Недоступно» states). Used by `InstallButton`.
    var textColor: Color?
    /// Opacity of a disabled button. Callers that already mute the label pass 1.
    var disabledOpacity = 0.45
    /// Replaces the tinted background. A tinted button on a `surface` card sits on `canvas`
    /// instead: the translucent `fill` over `surface` gives the accent text only 4.0:1 in dark mode.
    var background: Color?

    func makeBody(configuration: Configuration) -> some View {
        CapsuleButtonBody(style: self, configuration: configuration)
    }
}

private struct CapsuleButtonBody: View {
    let style: CapsuleButtonStyle
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @ScaledMetric(relativeTo: .subheadline) private var compactHeight = 32.0
    @ScaledMetric(relativeTo: .subheadline) private var compactMinWidth = 92.0

    var body: some View {
        Group {
            switch style.size {
            case .compact:
                configuration.label
                    .font(.buttonCompact)
                    .lineLimit(1)
                    .padding(.horizontal, AppSpacing.standard)
                    .frame(minWidth: compactMinWidth, minHeight: compactHeight)
                    .foregroundStyle(foreground)
                    .background(Capsule().fill(backgroundStyle))
                    // The visual capsule stays 32 pt tall; the touch target is 44 pt.
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            case .large:
                configuration.label
                    .font(.buttonLarge)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .foregroundStyle(foreground)
                    .background(Capsule().fill(backgroundStyle))
                    .contentShape(Capsule())
            }
        }
        .scaleEffect(configuration.isPressed ? 0.9 : 1)
        .opacity(isEnabled ? 1 : style.disabledOpacity)
        .shadow(color: style.kind == .filled ? AppPalette.brandDeep.opacity(configuration.isPressed ? 0.15 : 0.35) : .clear,
                radius: configuration.isPressed ? 4 : 10, y: configuration.isPressed ? 2 : 6)
        .animation(Motion.press, value: configuration.isPressed)
        .pressHaptic(configuration.isPressed)
    }

    /// Filled buttons wear the logo's gradient; the rest a flat tint.
    private var backgroundStyle: AnyShapeStyle {
        if style.kind == .filled { return AnyShapeStyle(AppPalette.brandGradient) }
        return AnyShapeStyle(style.background ?? AppPalette.fill)
    }

    private var foreground: Color {
        if let color = style.textColor { return color }
        switch style.kind {
        case .tinted: return AppPalette.accent
        case .filled: return AppPalette.onAccent
        case .destructive: return AppPalette.negative
        }
    }
}

extension ButtonStyle where Self == CapsuleButtonStyle {
    /// `.buttonStyle(.capsule(.filled))`: the app's one capsule button.
    static func capsule(_ kind: CapsuleButtonStyle.Kind = .tinted, size: CapsuleButtonStyle.Size = .compact) -> Self {
        CapsuleButtonStyle(kind: kind, size: size)
    }
}
