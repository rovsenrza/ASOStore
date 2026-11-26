import SwiftUI

/// Placeholder rows shaped like the rows that will replace them (icon 60, two lines, a 92×32
/// capsule, row height 76), with a light sweeping across: the list is on its way, and its layout
/// does not jump when it arrives.
struct SkeletonRows: View {
    var count = 6

    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                HStack(spacing: AppSpacing.cozy) {
                    AppRadius.shape(AppRadius.icon(IconSize.row))
                        .frame(width: IconSize.row, height: IconSize.row)
                    VStack(alignment: .leading, spacing: AppSpacing.compact) {
                        Capsule().frame(width: index.isMultiple(of: 2) ? 150 : 120, height: 13)
                        Capsule().frame(width: index.isMultiple(of: 3) ? 90 : 110, height: 11)
                    }
                    Spacer()
                    Capsule().frame(width: 92, height: 32)
                }
                .padding(.vertical, AppSpacing.compact)
                .frame(minHeight: 76)
                .foregroundStyle(AppPalette.fill)
                if index < count - 1 {
                    RowSeparator()
                }
            }
        }
        .shimmering()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Загрузка")
    }
}

/// Главная on its way: a featured card and a shelf.
struct FeedSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.generous) {
            AppRadius.shape(AppRadius.card)
                .fill(AppPalette.fill)
                .frame(height: FeaturedCard.minHeight)
                .shimmering()
                .padding(.horizontal, AppSpacing.standard)
            VStack(alignment: .leading, spacing: AppSpacing.cozy) {
                Capsule().fill(AppPalette.fill).frame(width: 180, height: 20).shimmering()
                SkeletonRows(count: 3)
            }
            .padding(.horizontal, AppSpacing.standard)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Загрузка")
    }
}

extension View {
    /// A highlight sweeping across the view's shapes (skeletons while content loads). Off under
    /// Reduce Motion.
    func shimmering() -> some View {
        modifier(Shimmer())
    }
}

private struct Shimmer: ViewModifier {
    @State private var phase: CGFloat = -1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay {
                GeometryReader { proxy in
                    LinearGradient(colors: [.clear, .white.opacity(0.35), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: proxy.size.width * 0.5)
                        .offset(x: phase * proxy.size.width * 1.5)
                        .blendMode(.plusLighter)
                }
                .mask(content)
                .opacity(reduceMotion ? 0 : 1)
                .allowsHitTesting(false)
            }
            .onAppear {
                withAnimation(.linear(duration: 1.3).repeatForever(autoreverses: false)) { phase = 1 }
            }
    }
}
