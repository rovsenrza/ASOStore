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
    static let minHeight = 232.0

    let app: StoreApp
    let eyebrow: String
    @Environment(\.zoomNamespace) private var zoom
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var route: AppRoute { AppRoute(app, from: "hero") }
    private var subtitle: String { app.subtitle.isEmpty ? app.category : app.subtitle }

    var body: some View {
        // The real icon at size and the name set large carry the card: no banner, no gradient.
        VStack(alignment: .leading, spacing: AppSpacing.standard) {
            NavigationLink(value: route) {
                VStack(alignment: .leading, spacing: AppSpacing.cozy) {
                    HStack(alignment: .top) {
                        AppIconView(app: app, size: IconSize.hero)
                            .zoomSource(route, in: zoom)
                        Spacer(minLength: AppSpacing.compact)
                        Text(eyebrow)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                    Text(app.name)
                        .font(.system(.title, design: .rounded).weight(.heavy))
                        .foregroundStyle(AppPalette.ink)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    Text(subtitle)
                        .font(.body)
                        .foregroundStyle(AppPalette.ink.opacity(0.72))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(eyebrow). \(app.name). \(subtitle)")
            }
            .buttonStyle(PressableStyle(scale: 0.98))
            Spacer(minLength: 0)
            HStack {
                AppActionButton(app: app)
                Spacer(minLength: 0)
                Text(app.category)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(AppSpacing.section)
        .frame(maxWidth: .infinity, minHeight: Self.minHeight, alignment: .topLeading)
        .background(AppPalette.surface, in: AppRadius.shape(AppRadius.card))
        .overlay { AppRadius.shape(AppRadius.card).strokeBorder(AppPalette.separator, lineWidth: 0.5) }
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
