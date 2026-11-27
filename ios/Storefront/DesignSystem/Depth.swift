import SwiftUI
import UIKit

/// Depth, motion and touch: the parts of the look that move. Every effect rests under
/// Reduce Motion, and none hides content.
extension View {
    /// Cards in a sideways carousel turn away in 3D and shrink as they leave the centre (iOS 17+;
    /// earlier systems scroll them flat).
    @ViewBuilder
    func carouselDepth() -> some View {
        if #available(iOS 17, *) {
            modifier(CarouselDepth())
        } else {
            self
        }
    }

    /// Content arriving on screen springs up into place once, a little later for each `index`.
    func popIn(_ index: Int = 0) -> some View {
        modifier(PopIn(index: index))
    }

    /// A slow float up and down, forever (decorative layers and hero icons only).
    func floating(_ amplitude: Double = 6, period: Double = 3.2, delay: Double = 0) -> some View {
        modifier(Floating(amplitude: amplitude, period: period, delay: delay))
    }

    /// A band of light sweeping across, every few seconds.
    func sheen() -> some View {
        modifier(Sheen())
    }

    /// A light tap under the finger when `pressed` turns true.
    func pressHaptic(_ pressed: Bool) -> some View {
        onChangeCompat(of: pressed) { isPressed in
            if isPressed { Haptics.press() }
        }
    }
}

enum Haptics {
    static func press() {
        let generator = UIImpactFeedbackGenerator(style: .soft)
        generator.impactOccurred(intensity: 0.7)
    }
}

@available(iOS 17, *)
private struct CarouselDepth: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else {
            content.scrollTransition(.interactive, axis: .horizontal, transition: Self.effect)
        }
    }

    /// Off the main actor: SwiftUI evaluates scroll transitions on its own thread.
    nonisolated static func effect(_ content: EmptyVisualEffect, _ phase: ScrollTransitionPhase) -> some VisualEffect {
        content
            .rotation3DEffect(.degrees(phase.value * -28), axis: (x: 0, y: 1, z: 0), anchor: phase.value < 0 ? .trailing : .leading, perspective: 0.6)
            .scaleEffect(1 - abs(phase.value) * 0.08)
            .offset(y: abs(phase.value) * 10)
    }
}

private struct PopIn: ViewModifier {
    let index: Int
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(shown || reduceMotion ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 18)
            .scaleEffect(shown || reduceMotion ? 1 : 0.96, anchor: .top)
            .onAppear {
                guard !shown else { return }
                withAnimation(.spring(response: 0.55, dampingFraction: 0.78).delay(Double(min(index, 8)) * 0.05)) {
                    shown = true
                }
            }
    }
}

private struct Floating: ViewModifier {
    let amplitude: Double
    let period: Double
    let delay: Double
    @State private var up = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .offset(y: reduceMotion ? 0 : (up ? -amplitude : amplitude))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: period).repeatForever(autoreverses: true).delay(delay)) {
                    up = true
                }
            }
    }
}

private struct Sheen: ViewModifier {
    @State private var sweep = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlay {
            if !reduceMotion {
                GeometryReader { proxy in
                    LinearGradient(colors: [.clear, .white.opacity(0.28), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: proxy.size.width * 0.45)
                        .rotationEffect(.degrees(18))
                        .offset(x: sweep ? proxy.size.width * 1.3 : -proxy.size.width * 0.7)
                        .onAppear {
                            withAnimation(.easeInOut(duration: 1.6).delay(1.2).repeatForever(autoreverses: false)) {
                                sweep = true
                            }
                        }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}
