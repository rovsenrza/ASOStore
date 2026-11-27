import SwiftUI

/// Главная, led by the apps themselves: the editor's pick, a typographic top list where the rank
/// numbers carry the contrast, a strip of icon cards, and plain category tiles. Flat grounds,
/// real icons in their own colours, the logo's blue only on the main action.
struct BentoFeed: View {
    let feed: FeedDTO

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.generous) {
            ForEach(feed.sections) { section in
                block(section)
            }
        }
    }

    @ViewBuilder
    private func block(_ section: FeedSectionDTO) -> some View {
        let apps = (section.apps ?? []).map(StoreApp.init)
        switch section.kind {
        case "featured" where !apps.isEmpty:
            FeaturedCarousel(title: section.title, apps: apps)
        case "carousel" where apps.count >= 3 && (section.id == "most_downloaded" || section.id == "trending"):
            TopList(title: section.title, apps: Array(apps.prefix(5)), all: apps)
        case "carousel" where !apps.isEmpty:
            IconStrip(title: section.title, apps: apps, meta: section.id == "new" ? .added : (section.id == "recently_updated" ? .updated : .none))
        case "categories":
            let categories = (section.categories ?? []).map(StoreCategory.init)
            if !categories.isEmpty { CategoryTiles(title: section.title, categories: categories) }
        default:
            EmptyView()
        }
    }
}

// MARK: - Top list: the rank numbers set large, in ink

private struct TopList: View {
    let title: String
    let apps: [StoreApp]
    let all: [StoreApp]

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.cozy) {
            SectionHeader(title, seeAll: AppListRoute(title: title, apps: all))
                .padding(.horizontal, AppSpacing.standard)
            VStack(spacing: 0) {
                ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in
                    TopRow(app: app, rank: index + 1, source: title)
                    if index < apps.count - 1 {
                        Rectangle().fill(AppPalette.separator).frame(height: 0.5)
                            .padding(.leading, 52)
                    }
                }
            }
            .padding(.horizontal, AppSpacing.standard)
            .padding(.vertical, AppSpacing.compact)
            .background(AppPalette.surface, in: AppRadius.shape(AppRadius.card))
            .overlay { AppRadius.shape(AppRadius.card).strokeBorder(AppPalette.separator, lineWidth: 0.5) }
            .padding(.horizontal, AppSpacing.standard)
        }
    }
}

private struct TopRow: View {
    let app: StoreApp
    let rank: Int
    let source: String
    @ScaledMetric(relativeTo: .title) private var rankWidth = 40.0

    var body: some View {
        HStack(spacing: AppSpacing.cozy) {
            NavigationLink(value: AppRoute(app, from: source)) {
                HStack(spacing: AppSpacing.cozy) {
                    Text("\(rank)")
                        .font(.system(.title, design: .rounded).weight(.heavy))
                        .foregroundStyle(AppPalette.ink)
                        .monospacedDigit()
                        .frame(width: rankWidth, alignment: .leading)
                    AppIconView(app: app, size: 52)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name)
                            .font(.rowTitle)
                            .foregroundStyle(AppPalette.ink)
                            .lineLimit(2)
                        Text(app.category)
                            .font(.rowSubtitle)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(RowPressStyle())
            AppActionButton(app: app)
        }
        .padding(.vertical, AppSpacing.compact)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - A strip of icon cards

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
                    ForEach(apps) { app in
                        IconCard(app: app, source: title, meta: meta)
                    }
                }
                .padding(.horizontal, AppSpacing.standard)
                .scrollTargetLayoutCompat()
            }
            .viewAlignedScrolling()
            .scrollIndicators(.hidden)
        }
    }
}

/// One app as a card: its icon at size, the name, one fact, the action. Flat, hairline-edged.
struct IconCard: View {
    let app: StoreApp
    let source: String
    let meta: AppRowMeta
    var width: CGFloat? = 152
    @Environment(\.zoomNamespace) private var zoom
    private var route: AppRoute { AppRoute(app, from: source) }

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.cozy) {
            NavigationLink(value: route) {
                VStack(alignment: .leading, spacing: AppSpacing.compact) {
                    AppIconView(app: app, size: 64)
                        .zoomSource(route, in: zoom)
                    Text(app.name)
                        .font(.rowTitle)
                        .foregroundStyle(AppPalette.ink)
                        .lineLimit(2, reservesSpace: true)
                        .multilineTextAlignment(.leading)
                    if let fact {
                        Text(fact)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle(scale: 0.97))
            AppActionButton(app: app)
        }
        .padding(AppSpacing.cozy)
        .frame(width: width)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .background(AppPalette.surface, in: AppRadius.shape(AppRadius.card))
        .overlay { AppRadius.shape(AppRadius.card).strokeBorder(AppPalette.separator, lineWidth: 0.5) }
    }

    private var fact: String? {
        switch meta {
        case .updated: app.version.isEmpty ? app.category : "Версия\u{00A0}\(app.version)"
        case .added: app.addedAt.map { RelativeDate.short($0) } ?? app.category
        case .text(let text): text
        case .none: app.category
        }
    }
}

// MARK: - Categories as plain tiles

private struct CategoryTiles: View {
    let title: String
    let categories: [StoreCategory]
    private let columns = [GridItem(.flexible(), spacing: AppSpacing.cozy), GridItem(.flexible(), spacing: AppSpacing.cozy)]

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.cozy) {
            SectionHeader(title)
                .padding(.horizontal, AppSpacing.standard)
            LazyVGrid(columns: columns, spacing: AppSpacing.cozy) {
                ForEach(categories) { category in
                    NavigationLink(value: category) {
                        HStack(spacing: AppSpacing.cozy) {
                            Image(systemName: category.systemImage)
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(AppPalette.accent)
                                .frame(width: 28)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(category.title)
                                    .font(.system(.subheadline, design: .rounded).weight(.bold))
                                    .foregroundStyle(AppPalette.ink)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                if let count = category.appCount {
                                    Text(Plural.apps(count))
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(AppSpacing.cozy)
                        .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
                        .background(AppPalette.surface, in: AppRadius.shape(AppRadius.control))
                        .overlay { AppRadius.shape(AppRadius.control).strokeBorder(AppPalette.separator, lineWidth: 0.5) }
                    }
                    .buttonStyle(PressableStyle(scale: 0.97))
                    .accessibilityIdentifier("category-\(category.id)")
                }
            }
            .padding(.horizontal, AppSpacing.standard)
        }
    }
}
