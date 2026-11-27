import SwiftUI

/// Главная as a bento showcase instead of store shelves: the editor's hero, a ranked block where
/// the leader takes a tall tile, a strip of big-icon cards, and colour tiles for categories.
struct BentoFeed: View {
    let feed: FeedDTO

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.generous) {
            ForEach(Array(feed.sections.enumerated()), id: \.element.id) { index, section in
                block(section, index: index)
            }
        }
    }

    @ViewBuilder
    private func block(_ section: FeedSectionDTO, index: Int) -> some View {
        let apps = (section.apps ?? []).map(StoreApp.init)
        switch section.kind {
        case "featured" where !apps.isEmpty:
            FeaturedCarousel(title: section.title, apps: apps)
        case "carousel" where apps.count >= 3 && (section.id == "most_downloaded" || section.id == "trending" || index % 2 == 1):
            RankedBento(title: section.title, apps: apps)
        case "carousel" where !apps.isEmpty:
            IconStrip(title: section.title, apps: apps, meta: section.id == "new" ? .added : (section.id == "recently_updated" ? .updated : .none))
        case "categories":
            let categories = (section.categories ?? []).map(StoreCategory.init)
            if !categories.isEmpty { CategoryBento(title: section.title, categories: categories) }
        default:
            EmptyView()
        }
    }
}

// MARK: - Ranked block: #1 tall, #2 and #3 square, the rest as numbered chips

private struct RankedBento: View {
    let title: String
    let apps: [StoreApp]

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.cozy) {
            SectionHeader(title, seeAll: AppListRoute(title: title, apps: apps))
                .padding(.horizontal, AppSpacing.standard)
            HStack(alignment: .top, spacing: AppSpacing.cozy) {
                BentoAppTile(app: apps[0], rank: 1, tall: true, source: title)
                    .popIn(0)
                VStack(spacing: AppSpacing.cozy) {
                    BentoAppTile(app: apps[1], rank: 2, tall: false, source: title).popIn(1)
                    BentoAppTile(app: apps[2], rank: 3, tall: false, source: title).popIn(2)
                }
            }
            .padding(.horizontal, AppSpacing.standard)
            if apps.count > 3 {
                ScrollView(.horizontal) {
                    HStack(spacing: AppSpacing.compact) {
                        ForEach(Array(apps.dropFirst(3).enumerated()), id: \.element.id) { offset, app in
                            RankChip(app: app, rank: offset + 4, source: title).popIn(offset + 3)
                        }
                    }
                    .padding(.horizontal, AppSpacing.standard)
                    .padding(.vertical, 6)
                }
                .scrollIndicators(.hidden)
            }
        }
    }
}

/// A tile with a big glossy icon on a wash of the icon's own colour, its rank set large.
private struct BentoAppTile: View {
    let app: StoreApp
    let rank: Int
    let tall: Bool
    let source: String
    @Environment(\.zoomNamespace) private var zoom
    private var route: AppRoute { AppRoute(app, from: source) }

    var body: some View {
        NavigationLink(value: route) {
            VStack(alignment: .leading, spacing: tall ? AppSpacing.cozy : AppSpacing.compact) {
                HStack(alignment: .top) {
                    AppIconView(app: app, size: tall ? 96 : 56)
                        .rotation3DEffect(.degrees(tall ? -8 : 0), axis: (x: 1, y: 0.5, z: 0), perspective: 0.5)
                        .floating(tall ? 4 : 0, period: 3.4)
                        .zoomSource(route, in: zoom)
                    Spacer(minLength: 0)
                    Text("\(rank)")
                        .font(.system(size: tall ? 64 : 34, weight: .black, design: .rounded))
                        .foregroundStyle(LinearGradient(colors: [AppPalette.brandDeep, AppPalette.brandSky], startPoint: .top, endPoint: .bottom))
                        .opacity(0.9)
                }
                if tall { Spacer(minLength: AppSpacing.compact) }
                Text(app.name)
                    .font(tall ? .system(.title3, design: .rounded).weight(.heavy) : .rowTitle)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if tall {
                    Text(app.subtitle.isEmpty ? app.category : app.subtitle)
                        .font(.rowSubtitle)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(AppSpacing.cozy)
            .frame(maxWidth: .infinity, minHeight: tall ? 300 : 144, alignment: .topLeading)
            .background {
                ZStack {
                    AppPalette.surface
                    LinearGradient(colors: [app.artwork.color.opacity(0.22), .clear], startPoint: .topLeading, endPoint: .bottomTrailing)
                }
            }
            .clipShape(AppRadius.shape(AppRadius.card))
            .overlay { AppRadius.shape(AppRadius.card).strokeBorder(.white.opacity(0.6), lineWidth: 1) }
            .shadow(color: app.artwork.color.opacity(0.18), radius: 14, y: 8)
            .contentShape(AppRadius.shape(AppRadius.card))
        }
        .buttonStyle(PressableStyle(scale: 0.95))
        .overlay(alignment: .bottomTrailing) {
            if tall {
                AppActionButton(app: app)
                    .padding(AppSpacing.cozy)
            }
        }
        .accessibilityLabel("\(rank). \(app.name)")
    }
}

/// #4 and later: a pill with the rank, the icon and the name, like the logo's pills.
private struct RankChip: View {
    let app: StoreApp
    let rank: Int
    let source: String

    var body: some View {
        NavigationLink(value: AppRoute(app, from: source)) {
            HStack(spacing: AppSpacing.compact) {
                Text("\(rank)")
                    .font(.system(.headline, design: .rounded).weight(.black))
                    .foregroundStyle(AppPalette.accent)
                    .frame(minWidth: 18)
                AppIconView(app: app, size: 36)
                Text(app.name)
                    .font(.system(.subheadline, design: .rounded).weight(.bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.leading, AppSpacing.cozy)
            .padding(.trailing, AppSpacing.standard)
            .padding(.vertical, 8)
            .background(AppPalette.surface, in: Capsule())
            .shadow(color: AppPalette.brandDeep.opacity(0.08), radius: 8, y: 4)
        }
        .buttonStyle(PressableStyle(scale: 0.94))
    }
}

// MARK: - A strip of big-icon cards

private struct IconStrip: View {
    let title: String
    let apps: [StoreApp]
    let meta: AppRowMeta

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.cozy) {
            SectionHeader(title, seeAll: AppListRoute(title: title, apps: apps, meta: meta))
                .padding(.horizontal, AppSpacing.standard)
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: AppSpacing.cozy) {
                    ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in
                        IconCard(app: app, source: title, meta: meta)
                            .carouselDepth()
                            .popIn(index)
                    }
                }
                .padding(.horizontal, AppSpacing.standard)
                .padding(.vertical, AppSpacing.compact)
                .scrollTargetLayoutCompat()
            }
            .viewAlignedScrolling()
            .scrollIndicators(.hidden)
        }
    }
}

struct IconCard: View {
    let app: StoreApp
    let source: String
    let meta: AppRowMeta
    var width: CGFloat? = 156
    @Environment(\.zoomNamespace) private var zoom
    private var route: AppRoute { AppRoute(app, from: source) }

    var body: some View {
        VStack(spacing: AppSpacing.compact) {
            NavigationLink(value: route) {
                VStack(spacing: AppSpacing.compact) {
                    AppIconView(app: app, size: 84)
                        .zoomSource(route, in: zoom)
                        .padding(.top, AppSpacing.cozy)
                    Text(app.name)
                        .font(.rowTitle)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let line = metaLine {
                        Text(line)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppPalette.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(AppPalette.fill, in: Capsule())
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle(scale: 0.94))
            AppActionButton(app: app)
        }
        .padding(.horizontal, AppSpacing.compact)
        .padding(.bottom, AppSpacing.compact)
        .frame(width: width)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .background {
            ZStack(alignment: .top) {
                AppPalette.surface
                app.artwork.color.opacity(0.16).frame(height: 70).blur(radius: 24)
            }
        }
        .clipShape(AppRadius.shape(AppRadius.card))
        .shadow(color: AppPalette.brandDeep.opacity(0.07), radius: 10, y: 5)
    }

    private var metaLine: String? {
        switch meta {
        case .updated: app.version.isEmpty ? nil : "v\(app.version)"
        case .added: app.addedAt.map { RelativeDate.short($0) }
        case .text(let text): text
        case .none: app.category
        }
    }
}

// MARK: - Categories as colour tiles

private struct CategoryBento: View {
    let title: String
    let categories: [StoreCategory]

    private let columns = [GridItem(.flexible(), spacing: AppSpacing.cozy), GridItem(.flexible(), spacing: AppSpacing.cozy)]

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.cozy) {
            SectionHeader(title)
                .padding(.horizontal, AppSpacing.standard)
            LazyVGrid(columns: columns, spacing: AppSpacing.cozy) {
                ForEach(Array(categories.enumerated()), id: \.element.id) { index, category in
                    NavigationLink(value: category) {
                        ZStack(alignment: .bottomLeading) {
                            LinearGradient(colors: [category.artwork.color, category.artwork.color.opacity(0.7)], startPoint: .topLeading, endPoint: .bottomTrailing)
                            Image(systemName: category.systemImage)
                                .font(.system(size: 64, weight: .bold))
                                .foregroundStyle(.white.opacity(0.22))
                                .rotationEffect(.degrees(-12))
                                .offset(x: 70, y: -26)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(category.title)
                                    .font(.system(.headline, design: .rounded).weight(.heavy))
                                    .foregroundStyle(.white)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                if let count = category.appCount {
                                    Text(Plural.apps(count))
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.white.opacity(0.85))
                                }
                            }
                            .padding(AppSpacing.cozy)
                        }
                        .frame(height: 104)
                        .clipShape(AppRadius.shape(AppRadius.card))
                        .shadow(color: category.artwork.color.opacity(0.3), radius: 12, y: 6)
                    }
                    .buttonStyle(PressableStyle(scale: 0.94))
                    .popIn(index)
                    .accessibilityIdentifier("category-\(category.id)")
                }
            }
            .padding(.horizontal, AppSpacing.standard)
        }
    }
}
