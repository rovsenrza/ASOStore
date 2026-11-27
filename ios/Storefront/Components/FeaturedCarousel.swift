import SwiftUI

/// Editor's picks as cards paging sideways (redesign spec §3.4). `title` is the feed section's
/// title, shown as each card's eyebrow. No page dots (the next card peeks in), no scale or
/// parallax while paging.
struct FeaturedCarousel: View {
    let title: String
    let apps: [StoreApp]

    var body: some View {
        ScrollView(.horizontal) {
            // Not lazy: the server sends at most seven cards, and every card is as tall as the tallest.
            HStack(spacing: AppSpacing.standard) {
                ForEach(apps) { app in
                    FeaturedCard(app: app, eyebrow: title)
                        .frame(maxHeight: .infinity)
                        .carouselDepth()
                        // The next card peeks 8 pt past the gap.
                        .horizontalContainerWidth(margin: AppSpacing.standard) { width in apps.count > 1 ? width - 24 : width }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .scrollTargetLayoutCompat()
        }
        .viewAlignedScrolling()
        .scrollIndicators(.hidden)
        .horizontalContentMargins(AppSpacing.standard)
    }
}

/// What the app is, in full, plus the real thing to look at: its name, the whole subtitle and,
/// when the listing has one, its first screenshot running off the card's bottom edge. Never a
/// placeholder picture, never an oversized symbol.
struct FeaturedCard: View {
    static let minHeight = 260.0
    static let screenshotWidth = 116.0

    let app: StoreApp
    let eyebrow: String
    @Environment(\.zoomNamespace) private var zoom
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var buttonHeight = 32.0

    private var route: AppRoute { AppRoute(app, from: "hero") }

    private var showsScreenshot: Bool {
        app.featureImageURL != nil && !dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        // The whole card opens the app; only the install button acts on its own, drawn over the
        // space the link reserves for it.
        NavigationLink(value: route) {
            HStack(alignment: .top, spacing: AppSpacing.cozy) {
                textColumn
                if showsScreenshot, let url = app.featureImageURL {
                    screenshot(url)
                }
            }
            .padding(.leading, AppSpacing.standard)
            .padding(.top, AppSpacing.standard)
            .padding(.trailing, AppSpacing.standard)
            .padding(.bottom, showsScreenshot ? 0 : AppSpacing.standard)
            .frame(maxWidth: .infinity, minHeight: Self.minHeight, alignment: .topLeading)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(eyebrow). \(app.name). \(subtitle)")
        }
        .buttonStyle(PressableStyle(scale: 0.95))
        .overlay(alignment: .bottomLeading) {
            AppActionButton(app: app)
                .environment(\.installButtonOnSurface, true)
                .padding(.leading, AppSpacing.standard)
                // The button's touch target is 44 pt around its 32 pt capsule.
                .padding(.bottom, AppSpacing.standard - 6)
        }
        .background {
            // The logo's language: its deep-to-sky gradient and two soft white pills.
            ZStack {
                AppPalette.brandGradient
                Capsule().fill(.white.opacity(0.14)).frame(width: 220, height: 64)
                    .rotationEffect(.degrees(-60)).offset(x: 120, y: -40)
                    .floating(10, period: 4.2)
                Capsule().fill(.white.opacity(0.09)).frame(width: 260, height: 64)
                    .rotationEffect(.degrees(60)).offset(x: 150, y: 70)
                    .floating(8, period: 5.0, delay: 0.8)
                Capsule().fill(.white.opacity(0.07)).frame(width: 200, height: 56)
                    .offset(x: 60, y: 120)
                    .floating(6, period: 3.6, delay: 0.4)
            }
            .accessibilityHidden(true)
        }
        .sheen()
        .clipShape(AppRadius.shape(AppRadius.card))
        .shadow(color: AppPalette.brandDeep.opacity(0.35), radius: 22, y: 14)
    }

    private var subtitle: String {
        app.subtitle.isEmpty ? app.category : app.subtitle
    }

    private var textColumn: some View {
        VStack(alignment: .leading, spacing: AppSpacing.cozy) {
            Text(eyebrow)
                .overlineStyle()
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .fixedSize(horizontal: false, vertical: true)

            AppIconView(app: app, size: IconSize.hero)
                .padding(4)
                .background(.white.opacity(0.25), in: AppRadius.shape(AppRadius.icon(IconSize.hero) + 4))
                .shadow(color: .black.opacity(0.25), radius: 16, y: 10)
                .rotation3DEffect(.degrees(-10), axis: (x: 1, y: 0.6, z: 0), perspective: 0.5)
                .floating(5, period: 3.0)
                .zoomSource(route, in: zoom)

            VStack(alignment: .leading, spacing: AppSpacing.tight) {
                Text(app.name)
                    .font(.cardTitle)
                    .foregroundStyle(.white)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                Text(subtitle)
                    .font(.rowSubtitle.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
            }
            .multilineTextAlignment(.leading)
            // Never compressed into less height than the wrapped text needs: the card grows instead.
            .fixedSize(horizontal: false, vertical: true)

            // Room for the install button drawn on top.
            Spacer(minLength: 0)
            Color.clear.frame(height: buttonHeight + AppSpacing.compact)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// The listing's first screenshot, top-aligned, with the top corners rounded; the card clips
    /// its bottom edge. No gradient or text over it.
    private func screenshot(_ url: URL) -> some View {
        Color.clear
            .frame(width: Self.screenshotWidth)
            .overlay(alignment: .top) {
                CachedImage(url: url, maxPixel: ImagePixels.screenshot) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    AppPalette.fill
                }
            }
            .clipShape(TopRoundedShape(radius: AppRadius.control))
            .accessibilityHidden(true)
    }
}

/// A rectangle with only its top corners rounded (`UnevenRoundedRectangle` is iOS 17).
private struct TopRoundedShape: Shape {
    let radius: Double

    nonisolated func path(in rect: CGRect) -> Path {
        let radius = min(radius, rect.width / 2, rect.height / 2)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        path.addArc(center: CGPoint(x: rect.minX + radius, y: rect.minY + radius), radius: radius, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.addArc(center: CGPoint(x: rect.maxX - radius, y: rect.minY + radius), radius: radius, startAngle: .degrees(270), endAngle: .degrees(0), clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
