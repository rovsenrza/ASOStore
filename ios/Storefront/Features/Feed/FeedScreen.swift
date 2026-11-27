import Combine
import SwiftUI

final class FeedModel: ObservableObject {
    @Published private(set) var state: LoadState<FeedDTO> = .loading
    @Published private(set) var isStale = false

    func load(_ catalog: CatalogRepository, kind: CatalogKind) async {
        do {
            let feed = try await catalog.feed(kind)
            isStale = feed.isStale
            state = feed.value.sections.isEmpty ? .empty : .loaded(feed.value)
        } catch is CancellationError {
            return
        } catch {
            state = LoadState(error: error)
        }
    }

    /// See `CatalogListModel.resumeIfStuck`: the same cancel-without-recovery gap applies here.
    func resumeIfStuck(_ catalog: CatalogRepository, kind: CatalogKind) {
        guard case .loading = state else { return }
        Task { await load(catalog, kind: kind) }
    }
}

/// Главная: editor's picks and shelves from the server's feed, then the categories and one row
/// that opens the whole catalog (redesign spec §4.2). The Каталог tab owns the endless list.
struct FeedScreen: View {
    var kind: CatalogKind = .all
    @Environment(\.catalog) private var catalog
    @EnvironmentObject private var session: SessionStore
    @StateObject private var model = FeedModel()
    @Namespace private var zoom
    /// Gates `resumeIfStuck` to re-appearances only: the first appearance is `.task`'s job,
    /// and firing it there too would just race the initial load.
    @State private var appearedOnce = false

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: AppSpacing.generous) {
                    SubscriptionExpiryBanner()
                        .padding(.horizontal, AppSpacing.standard)
                    StateContainerView(state: model.state, retry: reload, skeleton: .feed) { feed in
                        LazyVStack(alignment: .leading, spacing: AppSpacing.generous) {
                            if model.isStale {
                                StaleDataBanner().padding(.horizontal, AppSpacing.standard)
                            }
                            ForEach(feed.sections) { section in
                                FeedSectionView(section: section)
                            }
                            CatalogLinkRow(total: Self.total(of: feed))
                                .padding(.horizontal, AppSpacing.standard)
                        }
                    }
                    .frame(minHeight: 420, alignment: .top)
                    if case .empty = model.state {
                        CatalogLinkRow(total: nil)
                            .padding(.horizontal, AppSpacing.standard)
                    }
                }
                .padding(.top, AppSpacing.compact)
                .padding(.bottom, AppSpacing.generous)
            }
            .storeScreen("Главная")
            .refreshable { await model.load(catalog, kind: kind) }
            .environment(\.zoomNamespace, zoom)
            .storeDestinations()
            // Install buttons depend on who is signed in: reload when that changes.
            .task(id: session.user?.id) { await model.load(catalog, kind: kind) }
            .onAppear {
                if appearedOnce {
                    model.resumeIfStuck(catalog, kind: kind)
                }
                appearedOnce = true
            }
        }
    }

    private func reload() {
        Task { await model.load(catalog, kind: kind) }
    }

    /// The catalog's size, when the feed's categories say it (each app is in one category).
    private static func total(of feed: FeedDTO) -> Int? {
        let counts = feed.sections.flatMap { $0.categories ?? [] }.compactMap(\.appCount)
        return counts.isEmpty ? nil : counts.reduce(0, +)
    }
}

/// The last element of Главная: one row that switches to the Каталог tab.
private struct CatalogLinkRow: View {
    let total: Int?
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        Button {
            router.selectedTab = .catalog
        } label: {
            HStack(spacing: AppSpacing.cozy) {
                VStack(alignment: .leading, spacing: AppSpacing.tight) {
                    Text("Весь каталог")
                        .font(.rowTitle)
                        .foregroundStyle(.primary)
                    if let total {
                        Text(Plural.apps(total))
                            .font(.rowSubtitle)
                            .foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: AppSpacing.compact)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(AppSpacing.standard)
            .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
            .background(AppPalette.surface, in: AppRadius.shape(AppRadius.card))
            .contentShape(AppRadius.shape(AppRadius.card))
        }
        .buttonStyle(PressableStyle())
        .accessibilityIdentifier("browse-catalog")
        .accessibilityHint("Открывает вкладку «Каталог»")
    }
}

/// One server-defined feed section. Unknown kinds are skipped (docs/api/openapi.yaml).
struct FeedSectionView: View {
    let section: FeedSectionDTO

    var body: some View {
        switch section.kind {
        case "featured":
            if !apps.isEmpty {
                FeaturedCarousel(title: section.title, apps: apps)
            }
        case "carousel":
            if !apps.isEmpty {
                AppRowsSection(title: section.title, apps: apps, meta: meta)
            }
        case "categories":
            let categories = (section.categories ?? []).map(StoreCategory.init)
            if !categories.isEmpty {
                CategoryShelf(title: section.title, categories: categories)
            }
        default:
            EmptyView()
        }
    }

    private var apps: [StoreApp] {
        (section.apps ?? []).map(StoreApp.init)
    }

    /// Shelves say when: updated apps carry their version and date, new ones when they arrived.
    private var meta: AppRowMeta {
        switch section.id {
        case "recently_updated": .updated
        case "new": .added
        default: .none
        }
    }
}

/// Categories as tiles in two rows, paging sideways: glyph, name and how many apps.
struct CategoryShelf: View {
    let title: String
    let categories: [StoreCategory]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var tileWidth = 200.0

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.cozy) {
            SectionHeader(title)
                .padding(.horizontal, AppSpacing.standard)
            ScrollView(.horizontal) {
                // Two rows. Columns, not a LazyHGrid: a tile's height follows its text, so nothing
                // clips at large type sizes, and a grid row cannot grow with its content.
                LazyHStack(alignment: .top, spacing: AppSpacing.compact) {
                    ForEach(columns, id: \.first?.id) { column in
                        VStack(spacing: AppSpacing.compact) {
                            ForEach(column) { category in
                                NavigationLink(value: category) {
                                    CategoryTile(category: category)
                                }
                                .buttonStyle(PressableStyle())
                                .accessibilityIdentifier("category-\(category.id)")
                            }
                        }
                        // At accessibility sizes a tile outgrows the screen: one column, full width.
                        .horizontalContainerWidth(margin: AppSpacing.standard) { width in
                            isLargeText ? width : tileWidth
                        }
                    }
                }
                .scrollTargetLayoutCompat()
            }
            .viewAlignedScrolling()
            .scrollIndicators(.hidden)
            .horizontalContentMargins(AppSpacing.standard)
        }
    }

    private var isLargeText: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    private var columns: [[StoreCategory]] {
        stride(from: 0, to: categories.count, by: 2).map { Array(categories[$0 ..< min($0 + 2, categories.count)]) }
    }
}

private struct CategoryTile: View {
    let category: StoreCategory
    @ScaledMetric(relativeTo: .title3) private var glyphWidth = 28.0

    var body: some View {
        HStack(spacing: AppSpacing.cozy) {
            Image(systemName: category.systemImage)
                .font(.title3)
                .foregroundStyle(AppPalette.accent)
                .frame(width: glyphWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(category.title)
                    .font(.rowSubtitle.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                if let count = category.appCount {
                    Text(Plural.apps(count))
                        .font(.meta)
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, AppSpacing.cozy)
        .padding(.vertical, AppSpacing.compact)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
        .background(AppPalette.surface, in: AppRadius.shape(AppRadius.control))
        .contentShape(AppRadius.shape(AppRadius.control))
    }
}

#Preview {
    FeedScreen()
        .previewEnvironment()
}
