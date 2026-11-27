import Foundation
import Combine

/// The full catalog as one list, a page at a time: Каталог and «Все приложения» on Главная.
final class CatalogListModel: ObservableObject {
    struct Filter: Equatable {
        var kind = CatalogKind.all
        var category: String?
        var sort = CatalogSort.featured
        /// Поиск: only apps matching this term, in the server's order (`sort` is not sent).
        var search: String?
    }

    enum More: Equatable {
        case idle, loading, failed, exhausted
    }

    @Published var filter = Filter()
    /// The first page: drives the screen's loading, empty and error states.
    @Published private(set) var state: LoadState<[StoreApp]> = .loading
    /// Later pages, loaded as the end of the list comes into view.
    @Published private(set) var more: More = .idle
    @Published private(set) var total: Int?

    private var page = 0
    /// A reply to an older filter must not land in the new list.
    private var generation = 0
    /// When the first page last arrived (a full reload or a quiet refresh).
    private(set) var lastLoadedAt: Date?
    /// The generation whose first-page request is running now.
    private var loadingGeneration: Int?
    /// Set while a quiet refresh runs, so a second one does not start beside it.
    private var isRefreshing = false

    /// A first-page request is running.
    var isLoading: Bool { loadingGeneration != nil || isRefreshing }

    var apps: [StoreApp] { state.value ?? [] }

    init(sort: CatalogSort = .featured) {
        filter.sort = sort
    }

    /// Retries a load that was cancelled mid-flight without ever producing a result. Pushing
    /// another screen onto the nav stack cancels this view's own `.task`, and nothing restarts
    /// it on return since the reload key didn't change — the list is stuck on its loading
    /// skeleton until a manual pull-to-refresh. Call from `.onAppear` on every appearance
    /// after the first (the first is `.task`'s job; calling this there too would just race it).
    func resumeIfStuck(_ catalog: CatalogRepository) {
        guard case .loading = state else { return }
        Task { await reload(catalog) }
    }

    /// - Parameter fresh: show the loading state instead of keeping the previous list on
    ///   screen while the new one loads (a new search term: the old results are not an answer to it).
    func reload(_ catalog: CatalogRepository, fresh: Bool = false) async {
        generation += 1
        let current = generation
        loadingGeneration = current
        defer { if loadingGeneration == current { loadingGeneration = nil } }
        if fresh || state.value == nil { state = .loading }
        more = .idle
        do {
            let result = try await catalog.list(kind: filter.kind, category: filter.category, sort: filter.sort, search: filter.search, page: 1)
            guard current == generation else { return }
            page = 1
            total = result.total
            state = result.apps.isEmpty ? .empty : .loaded(result.apps.map(StoreApp.init))
            more = result.hasMore ? .idle : .exhausted
            lastLoadedAt = .now
        } catch is CancellationError {
            return
        } catch {
            guard current == generation else { return }
            state = LoadState(error: error)
        }
    }

    /// For a screen that comes back (its tab reappears, the app returns to the foreground): bring
    /// the list up to date without a spinner. A list that is still loading, empty or showing an
    /// error is simply loaded again; a list on screen is only refreshed once `interval` seconds
    /// have passed since it last arrived, so flipping between tabs does not hit the server.
    func refreshIfStale(_ catalog: CatalogRepository, olderThan interval: TimeInterval = 60, now: Date = .now) async {
        guard !isLoading else { return }
        guard case .loaded = state else {
            await reload(catalog)
            return
        }
        guard more != .loading, lastLoadedAt.map({ now.timeIntervalSince($0) >= interval }) ?? true else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let current = generation
        guard let result = try? await catalog.list(kind: filter.kind, category: filter.category, sort: filter.sort, search: filter.search, page: 1),
              current == generation, more != .loading, case .loaded(let shown) = state else { return }
        let fresh = result.apps.map(StoreApp.init)
        total = result.total
        lastLoadedAt = .now
        if page <= 1 {
            // Only the first page is on screen: it is replaced, in the server's current order.
            state = fresh.isEmpty ? .empty : .loaded(fresh)
            more = result.hasMore ? .idle : .exhausted
        } else {
            // Later pages are on screen: keep the order the customer scrolled through, and
            // update the apps that are in it (install states, versions).
            let byID = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            state = .loaded(shown.map { byID[$0.id] ?? $0 })
        }
    }

    /// Called as each row appears: fetches the next page when the last rows show up.
    func loadMore(after app: StoreApp, _ catalog: CatalogRepository) async {
        let apps = apps
        guard more == .idle, let index = apps.firstIndex(of: app), index >= apps.count - 6 else { return }
        await loadNextPage(catalog)
    }

    func loadNextPage(_ catalog: CatalogRepository) async {
        guard more == .idle || more == .failed, case .loaded(let loaded) = state else { return }
        let current = generation
        more = .loading
        do {
            let result = try await catalog.list(kind: filter.kind, category: filter.category, sort: filter.sort, search: filter.search, page: page + 1)
            guard current == generation else { return }
            page += 1
            // Listings can shift between pages while someone publishes; never show one twice.
            let known = Set(loaded.map(\.id))
            state = .loaded(loaded + result.apps.map(StoreApp.init).filter { !known.contains($0.id) })
            total = result.total
            more = result.hasMore ? .idle : .exhausted
        } catch is CancellationError {
            if current == generation { more = .idle }
        } catch {
            if current == generation { more = .failed }
        }
    }
}
