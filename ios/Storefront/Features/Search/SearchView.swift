import Combine
import SwiftUI

final class SearchModel: ObservableObject {
    enum Listing: String, CaseIterable, Identifiable {
        case updated, new
        var id: String { rawValue }
        var title: String { self == .updated ? "Обновлено" : "Новое" }
    }

    @Published var query = ""
    @Published var listing: Listing = .updated

    /// What is being searched for, or nil while the field is empty.
    var term: String? {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? nil : term
    }

    /// Debounced: typing cancels the previous search (FULL_PLAN §11 "search remains responsive").
    /// The results are a paged list like Каталог, so they keep loading as the list is scrolled.
    func search(_ catalog: CatalogRepository, into results: CatalogListModel) async {
        guard let term else { return }
        do {
            try await Task.sleep(for: .milliseconds(300))
        } catch {
            return
        }
        results.filter.search = term
        await results.reload(catalog, fresh: true)
    }
}

/// Поиск: the typed query's results, or the whole catalog newest-update-first and newest-listing-first
/// (redesign spec §4.3).
struct SearchView: View {
    @Environment(\.catalog) private var catalog
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var session: SessionStore
    @EnvironmentObject private var router: AppRouter
    @StateObject private var model = SearchModel()
    /// «Обновлено» and «Новое»: the whole catalog in that order, a page at a time.
    @StateObject private var updated = CatalogListModel(sort: .updated)
    @StateObject private var newest = CatalogListModel(sort: .new)
    /// What the typed query found, a page at a time.
    @StateObject private var results = CatalogListModel()
    @FocusState private var searching: Bool
    @Namespace private var zoom
    /// Gates the reload on return to the tab: the first appearance is `.task`'s job.
    @State private var appearedOnce = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: AppSpacing.cozy) {
                    SearchField(text: $model.query, prompt: "Приложения, игры, издатели", isFocused: $searching)
                        .padding(.horizontal, AppSpacing.standard)
                    if isSearching {
                        searchResults
                    } else {
                        listingPicker
                            .padding(.horizontal, AppSpacing.standard)
                        CatalogAppList(model: list(model.listing), source: "search-\(model.listing.rawValue)", meta: meta(model.listing)) {
                            reloadLists()
                        }
                        .padding(.horizontal, AppSpacing.standard)
                        .frame(minHeight: 300, alignment: .top)
                    }
                }
                .padding(.bottom, AppSpacing.generous)
            }
            .scrollDismissesKeyboard(.immediately)
            .storeScreen("Поиск")
            .refreshable { await reloadAll() }
            .task(id: model.term) { await model.search(catalog, into: results) }
            // The install buttons depend on who is signed in: reload when that changes.
            .task(id: session.user?.id) { await reloadAll() }
            .onAppear {
                if appearedOnce { refreshOnReturn() }
                appearedOnce = true
            }
            .onChangeCompat(of: scenePhase) { phase in
                // Hidden tabs wait for their own return; the first load is `.task`'s job.
                if phase == .active, updated.lastLoadedAt != nil, router.selectedTab == .search { refreshOnReturn() }
            }
            .environment(\.zoomNamespace, zoom)
            .storeDestinations()
        }
    }

    private var isSearching: Bool {
        model.term != nil
    }

    /// «Обновлено» / «Новое»: the system segmented control, hidden while a query is typed.
    private var listingPicker: some View {
        Picker("Список", selection: $model.listing) {
            ForEach(SearchModel.Listing.allCases) { listing in
                Text(listing.title)
                    .tag(listing)
                    .accessibilityIdentifier("listing-\(listing.rawValue)")
            }
        }
        .pickerStyle(.segmented)
        .selectionFeedback(trigger: model.listing)
    }

    @ViewBuilder
    private var searchResults: some View {
        // Typing has not reached the server yet (debounce): the list still answers the old term.
        if results.filter.search != model.term {
            SkeletonRows()
                .padding(.horizontal, AppSpacing.standard)
                .frame(minHeight: 300, alignment: .top)
        } else if case .empty = results.state {
            SearchUnavailableView(text: model.term ?? model.query)
                .frame(minHeight: 300)
        } else {
            CatalogAppList(model: results, source: "search", retry: retrySearch)
                .padding(.horizontal, AppSpacing.standard)
                .frame(minHeight: 300, alignment: .top)
        }
    }

    private func retrySearch() {
        Task { await results.reload(catalog, fresh: true) }
    }

    private func list(_ listing: SearchModel.Listing) -> CatalogListModel {
        listing == .updated ? updated : newest
    }

    /// The line under each row: the version and when it came out, or when the listing was added.
    private func meta(_ listing: SearchModel.Listing) -> AppRowMeta {
        listing == .updated ? .updated : .added
    }

    private func reloadLists() {
        Task { await reloadAll() }
    }

    private func reloadAll() async {
        async let first: Void = updated.reload(catalog)
        async let second: Void = newest.reload(catalog)
        // A query on screen shows install buttons too.
        if model.term != nil { await results.reload(catalog) }
        _ = await (first, second)
    }

    /// The tab reappeared or the app came back to the foreground: lists that are stuck or stale
    /// are refreshed (throttled to once a minute), so nothing stays on a skeleton or an old state.
    private func refreshOnReturn() {
        Task {
            async let first: Void = updated.refreshIfStale(catalog)
            async let second: Void = newest.refreshIfStale(catalog)
            if let term = model.term {
                // Results that answer an older term are searched again, not refreshed.
                if results.filter.search != term {
                    await model.search(catalog, into: results)
                } else {
                    await results.refreshIfStale(catalog)
                }
            }
            _ = await (first, second)
        }
    }
}

#Preview {
    SearchView()
        .previewEnvironment()
}
