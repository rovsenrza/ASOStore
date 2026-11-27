import SwiftUI

/// Каталог: every published app in one list. Kind, category and order narrow it down;
/// nothing is hidden behind a shelf, so browsing works without search (redesign spec §4.3).
struct CatalogView: View {
    @Environment(\.catalog) private var catalog
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var session: SessionStore
    @EnvironmentObject private var router: AppRouter
    @StateObject private var model = CatalogListModel()
    @State private var path = NavigationPath()
    @State private var categories: [StoreCategory] = []
    @Namespace private var zoom
    /// Gates the reload on return to the tab: the first appearance is `.task`'s job.
    @State private var appearedOnce = false

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                    count
                        .padding(.horizontal, AppSpacing.standard)
                        .padding(.bottom, AppSpacing.compact)

                    Section {
                        CatalogAppList(model: model, source: "catalog", meta: Self.meta(for: model.filter.sort), retry: reload)
                            .padding(.horizontal, AppSpacing.standard)
                    } header: {
                        CatalogFilterBar(filter: $model.filter, categories: categories)
                    }
                }
                .padding(.bottom, AppSpacing.generous)
            }
            .storeScreen("Каталог")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    SortMenu(sort: $model.filter.sort, inToolbar: true)
                }
            }
            .refreshable {
                async let list: Void = model.reload(catalog)
                async let chips: Void = loadCategories()
                _ = await (list, chips)
            }
            .environment(\.zoomNamespace, zoom)
            .storeDestinations()
            .task(id: CatalogReloadKey(filter: model.filter, user: session.user?.id)) { await model.reload(catalog) }
            .task { await loadCategories(onlyIfEmpty: true) }
            .onChangeCompat(of: router.requestedAppID, initial: true) { id in
                guard let id else { return }
                path.append(AppRoute(.loading(id: id), from: AppRoute.link))
                router.requestedAppID = nil
            }
            .onAppear {
                if appearedOnce { refreshOnReturn() }
                appearedOnce = true
            }
            .onChangeCompat(of: scenePhase) { phase in
                // Hidden tabs wait for their own return; the first load is `.task`'s job.
                if phase == .active, model.lastLoadedAt != nil, router.selectedTab == .catalog { refreshOnReturn() }
            }
        }
    }

    /// «223 приложения» under the title; while unknown the line keeps its height.
    private var count: some View {
        Group {
            if let total = model.total {
                Text(Plural.apps(total))
                    .numericTransition(Double(total))
            } else {
                Text(" ")
            }
        }
        .font(.meta)
        .foregroundStyle(.secondary)
        .animation(Motion.state, value: model.total)
    }

    private func reload() {
        Task { await model.reload(catalog) }
    }

    /// The tab reappeared or the app came back to the foreground: a list that is stuck or
    /// stale is refreshed (throttled), and category chips that never loaded are tried again.
    private func refreshOnReturn() {
        Task {
            async let list: Void = model.refreshIfStale(catalog)
            async let chips: Void = loadCategories(onlyIfEmpty: true)
            _ = await (list, chips)
        }
    }

    /// The category chips. A failed request leaves them empty and is tried again on the next
    /// pull-to-refresh or return to the tab (a chip row that never appears is not an answer).
    private func loadCategories(onlyIfEmpty: Bool = false) async {
        guard !(onlyIfEmpty && !categories.isEmpty), let feed = try? await catalog.feed(.all) else { return }
        let loaded = feed.value.sections.flatMap { $0.categories ?? [] }.map(StoreCategory.init)
        if !loaded.isEmpty { categories = loaded }
    }

    /// The line under each row follows the order: «обновлено …» when sorted by updates,
    /// «Добавлено …» when sorted by newest.
    static func meta(for sort: CatalogSort) -> AppRowMeta {
        switch sort {
        case .updated: .updated
        case .new: .added
        case .featured, .name: .none
        }
    }
}

/// Reload when the filter changes, and when the account does (install states depend on it).
struct CatalogReloadKey: Equatable {
    let filter: CatalogListModel.Filter
    let user: String?
}

// MARK: - Filters

/// Pinned above the list: kind and category (the order is in the navigation bar). Its background
/// is opaque, so rows scrolling under it never show through, with a hairline along the bottom edge.
struct CatalogFilterBar: View {
    @Binding var filter: CatalogListModel.Filter
    let categories: [StoreCategory]
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.compact) {
            kindPicker
                .padding(.horizontal, AppSpacing.standard)

            if !visibleCategories.isEmpty {
                categoryChips
            }
        }
        .padding(.vertical, AppSpacing.compact)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.canvas)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(AppPalette.separator)
                .frame(height: 1 / displayScale)
                .accessibilityHidden(true)
        }
        .onChangeCompat(of: filter.kind) { _ in
            // A games category makes no sense under «Приложения».
            if let category = filter.category, !visibleCategories.contains(where: { $0.id == category }) {
                filter.category = nil
            }
        }
    }

    /// Все / Приложения / Игры: the system segmented control. Each segment keeps its UI-test identifier.
    private var kindPicker: some View {
        Picker("Тип", selection: $filter.kind) {
            ForEach([CatalogKind.all, .apps, .games], id: \.self) { kind in
                Text(Self.title(kind))
                    .tag(kind)
                    .accessibilityIdentifier("kind-\(kind.rawValue)")
            }
        }
        .pickerStyle(.segmented)
        .selectionFeedback(trigger: filter.kind)
    }

    private var categoryChips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: AppSpacing.compact) {
                FilterChip(title: "Все категории", isSelected: filter.category == nil) {
                    filter.category = nil
                }
                .accessibilityIdentifier("category-all")
                ForEach(visibleCategories) { category in
                    FilterChip(title: category.title, systemImage: category.systemImage, isSelected: filter.category == category.id) {
                        filter.category = filter.category == category.id ? nil : category.id
                    }
                    .accessibilityIdentifier("category-\(category.id)")
                }
            }
        }
        .scrollIndicators(.hidden)
        .horizontalContentMargins(AppSpacing.standard)
        .selectionFeedback(trigger: filter.category)
    }

    private var visibleCategories: [StoreCategory] {
        switch filter.kind {
        case .all: categories
        case .apps: categories.filter { $0.kind == nil || $0.kind == "APPS" }
        case .games: categories.filter { $0.kind == nil || $0.kind == "GAMES" }
        }
    }

    static func title(_ kind: CatalogKind) -> String {
        switch kind {
        case .all: "Все"
        case .apps: "Приложения"
        case .games: "Игры"
        }
    }
}

/// Order of the list: a toolbar menu, or a plain circle button where there is no toolbar.
struct SortMenu: View {
    @Binding var sort: CatalogSort
    /// In the navigation bar the system draws the button; elsewhere it gets its own circle.
    var inToolbar = false

    var body: some View {
        Menu {
            Picker("Сортировка", selection: $sort) {
                ForEach(CatalogSort.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }
        } label: {
            if inToolbar {
                Image(systemName: "arrow.up.arrow.down")
            } else {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.buttonCompact)
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .background(AppPalette.fill, in: Circle())
            }
        }
        .accessibilityLabel("Сортировка: \(sort.title)")
        .selectionFeedback(trigger: sort)
    }
}

// MARK: - List

/// The rows of a CatalogListModel, loading the next page as the end comes into view.
struct CatalogAppList: View {
    @ObservedObject var model: CatalogListModel
    /// Names the list for zoom transitions.
    let source: String
    /// The line under each row's subtitle.
    var meta: AppRowMeta = .none
    let retry: () -> Void
    @Environment(\.catalog) private var catalog

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(model: CatalogListModel, source: String, meta: AppRowMeta = .none, retry: @escaping () -> Void) {
        self.model = model
        self.source = source
        self.meta = meta
        self.retry = retry
    }

    var body: some View {
        switch model.state {
        case .loading:
            SkeletonRows()
                .transition(.opacity)
        case .loaded(let apps):
            VStack(spacing: AppSpacing.cozy) {
                // A grid of big-icon cards, not a store list: two columns, more at large widths,
                // one at accessibility text sizes.
                LazyVGrid(columns: [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 300 : 150), spacing: AppSpacing.cozy)], spacing: AppSpacing.cozy) {
                    ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in
                        IconCard(app: app, source: source, meta: meta, width: nil)
                            .popIn(index % 12)
                            .onAppear {
                                Task { await model.loadMore(after: app, catalog) }
                            }
                    }
                }
                footer
            }
            .padding(.vertical, AppSpacing.compact)
        default:
            StateContainerView(state: model.state, retry: retry) { _ in EmptyView() }
                .frame(minHeight: 320)
        }
    }

    @ViewBuilder
    private var footer: some View {
        switch model.more {
        case .loading:
            SkeletonRows(count: 2)
        case .failed:
            Button("Не удалось загрузить. Повторить") {
                Task { await model.loadNextPage(catalog) }
            }
            .buttonStyle(.capsule(.tinted))
            .frame(maxWidth: .infinity)
            .padding(.vertical, AppSpacing.standard)
        case .exhausted:
            if let total = model.total, total > 8 {
                Text("Это все: \(Plural.apps(total))")
                    .font(.meta)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, AppSpacing.section)
            }
        case .idle:
            EmptyView()
        }
    }
}
