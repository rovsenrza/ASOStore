import SwiftUI

/// Server progress made continuous: it eases to each report, then creeps towards the next
/// step so the bar keeps moving while Apple or the signer works. It never passes the value
/// of the next report, and never goes back.
struct SmoothedProgress<Content: View>: View {
    let progress: Double?
    @ViewBuilder let content: (_ shown: Double, _ stage: InstallStage) -> Content

    @State private var shown = 0.03
    /// Stale creep animations must not undo a newer report.
    @State private var generation = 0

    var body: some View {
        content(shown, InstallStage(progress: progress))
            .onChangeCompat(of: progress, initial: true) { reported in
                advance(to: reported)
            }
    }

    private func advance(to reported: Double?) {
        generation += 1
        let current = generation
        let stage = InstallStage(progress: reported)
        let target = max(shown, reported ?? 0.04)

        let creep = {
            guard current == generation else { return }
            // Slower the closer it gets; stops short of where the next report lands.
            withAnimation(.easeOut(duration: 40)) {
                shown = max(target, stage.ceiling - 0.03)
            }
        }
        if #available(iOS 17, *) {
            withAnimation(.smooth(duration: 0.7)) {
                shown = target
            } completion: {
                creep()
            }
        } else {
            withAnimation(.easeInOut(duration: 0.7)) {
                shown = target
            }
            Task {
                try? await Task.sleep(for: .milliseconds(700))
                creep()
            }
        }
    }
}

/// A determinate ring in the accent colour.
struct ProgressRing: View {
    let progress: Double
    var lineWidth: CGFloat = 3

    var body: some View {
        ZStack {
            Circle()
                .stroke(AppPalette.accent.opacity(0.2), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(AppPalette.accent, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
    }
}

/// «42 %», counting through every value while the progress animates.
struct AnimatedPercent: View, Animatable {
    var value: Double

    var animatableData: Double {
        get { value }
        set { value = newValue }
    }

    var body: some View {
        Text("\(Int((min(value, 1) * 100).rounded())) %")
            .monospacedDigit()
    }
}

/// The large install button's progress: what is happening, how far, and which of the four steps.
/// Same minimum height as the button it replaces; no background, no glass, no sheen.
struct InstallProgressBar: View {
    let progress: Double?
    /// The app or clone name, for VoiceOver.
    var subject: String?

    var body: some View {
        SmoothedProgress(progress: progress) { shown, stage in
            VStack(alignment: .leading, spacing: AppSpacing.compact) {
                HStack(alignment: .firstTextBaseline) {
                    Text(stage.title)
                        .font(.rowSubtitle.weight(.semibold))
                        .id(stage)
                        .transition(.opacity)
                    Spacer()
                    AnimatedPercent(value: shown)
                        .font(.rowSubtitle)
                        .foregroundStyle(.secondary)
                }

                track(shown)

                Text("Шаг \(Self.step(stage)) из 4")
                    .font(.meta)
                    .foregroundStyle(.secondary)
            }
            .animation(Motion.state, value: stage)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(subject.map { "Подготовка \($0)" } ?? "Подготовка")
            .accessibilityValue("\(stage.title), \(Int(shown * 100)) %")
        }
    }

    private func track(_ shown: Double) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(AppPalette.accent.opacity(0.16))
                Capsule()
                    .fill(AppPalette.accent)
                    .frame(width: max(4, proxy.size.width * shown))
            }
        }
        .frame(height: 4)
    }

    /// Profile, signing, checking, done: the steps a customer can make sense of.
    static func step(_ stage: InstallStage) -> Int {
        switch stage {
        case .queued, .profile: 1
        case .waitingForSigner, .signing: 2
        case .verifying, .finishing: 3
        case .ready: 4
        }
    }
}
