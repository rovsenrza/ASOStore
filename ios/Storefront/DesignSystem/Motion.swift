import SwiftUI

/// The app's few animation curves. Springs everywhere a finger is involved,
/// so motion follows the gesture instead of a clock.
enum Motion {
    /// Press feedback: quick, a little bounce.
    static let press = Animation.spring(response: 0.3, dampingFraction: 0.55)
    /// A control changing what it shows (install → progress → ready).
    static let state = Animation.spring(response: 0.42, dampingFraction: 0.86)
    /// Content arriving on screen.
    static let reveal = Animation.spring(response: 0.55, dampingFraction: 0.9)
    /// Filters and selection indicators sliding between options.
    static let select = Animation.spring(response: 0.34, dampingFraction: 0.82)
}

/// Cards (featured, shelf card, category tile) sink slightly under the finger.
struct PressableStyle: ButtonStyle {
    var scale = 0.98

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .rotation3DEffect(.degrees(configuration.isPressed ? 4 : 0), axis: (x: 1, y: 0, z: 0), perspective: 0.5)
            .brightness(configuration.isPressed ? -0.03 : 0)
            .animation(Motion.press, value: configuration.isPressed)
            .pressHaptic(configuration.isPressed)
    }
}

/// Rows that navigate: the content dims, no scale.
struct RowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(Motion.press, value: configuration.isPressed)
    }
}
