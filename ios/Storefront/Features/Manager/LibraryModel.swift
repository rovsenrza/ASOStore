import Foundation
import Combine

/// What «Мои приложения» shows (redesign spec §4.4): the customer's library from the server,
/// plus which delivered apps have a newer version, which the library endpoint cannot say yet.
///
/// The update state comes from the catalog: an app with a pending update was updated recently,
/// so it is on the first pages of the list sorted by update date. The catalog pass failing never
/// fails the screen; the library shows without «Обновления».
@MainActor
final class LibraryModel: ObservableObject {
    typealias LibraryLoader = () async throws -> [InstallationDTO]
    typealias CatalogLoader = (_ page: Int) async throws -> CatalogPage

    /// Which section a row belongs to.
    enum Group: Hashable {
        /// Preparing, ready to install, failed: something is waiting for the customer or the server.
        case inProgress
        /// Delivered, and the catalog has a newer version.
        case updates
        /// Delivered, nothing newer.
        case installed
    }

    /// One app, once: its newest installation and what the catalog knows about it.
    struct Item: Identifiable, Hashable {
        let installation: InstallationDTO
        let catalogApp: StoreApp?
        let hasUpdate: Bool

        var id: String { installation.app.id }

        /// The app for the row's button and icon. Its state is the one the section was built from,
        /// so a row never says «Заново» under «Обновления». The coordinator's live state still wins
        /// in `AppActionButton`.
        var app: StoreApp {
            let state: InstallState = hasUpdate ? .updateAvailable : installation.installState
            if var known = catalogApp?.withInstallState(state) {
                known.iconURL = known.iconURL ?? installation.app.iconUrl
                return known
            }
            return StoreApp(
                id: installation.app.id, name: installation.app.name, subtitle: "", category: "", developer: "",
                systemImage: "app.fill", artwork: .derived(from: installation.app.id),
                installState: state, iconURL: installation.app.iconUrl
            )
        }

        /// What the app page opens with: the catalog's app when known, else just the ID.
        var routeApp: StoreApp {
            catalogApp ?? .loading(id: installation.app.id)
        }
    }

    struct Sections: Equatable {
        var inProgress: [Item] = []
        var updates: [Item] = []
        var installed: [Item] = []

        var isEmpty: Bool { inProgress.isEmpty && updates.isEmpty && installed.isEmpty }
        /// Changes when a row appears, disappears or moves between sections.
        var layout: [String] {
            inProgress.map { "p-\($0.id)" } + updates.map { "u-\($0.id)" } + installed.map { "i-\($0.id)" }
        }
    }

    /// The library (one entry per installation, as the server lists it); drives loading, offline
    /// and signed-out states.
    @Published private(set) var state: LoadState<[InstallationDTO]> = .loading
    /// Catalog entries for the library's apps, by app ID: update state, icons, versions.
    @Published private(set) var catalogApps: [String: StoreApp] = [:]
    private(set) var loadedAt: Date?
    private(set) var isLoading = false
    /// The last load did not finish its catalog pass (cancelled by a push or a tab switch, or the
    /// library failed): returning to the tab loads again instead of waiting for `staleAfter`.
    private(set) var isIncomplete = true

    /// The catalog is paged at most this many times looking for the delivered apps.
    static let maxCatalogPages = 6
    static let catalogPageSize = 50
    /// Coming back to the tab after this long reloads.
    static let staleAfter: TimeInterval = 5 * 60

    private var generation = 0
    private var owner: String?
    private let now: () -> Date

    init(now: @escaping () -> Date = { Date() }) {
        self.now = now
    }

    // MARK: Sections

    func sections(live: [String: InstallationDTO] = [:]) -> Sections {
        guard let library = state.value else { return Sections() }
        return Self.sections(library: library, live: live, catalogApps: catalogApps)
    }

    /// Splits the library into the three sections. One row per app ID: the newest installation
    /// wins, and the coordinator's live installation (started or followed in this session) beats
    /// both.
    static func sections(library: [InstallationDTO], live: [String: InstallationDTO] = [:], catalogApps: [String: StoreApp] = [:]) -> Sections {
        var newest: [String: InstallationDTO] = [:]
        var order: [String] = []
        for installation in library {
            let id = installation.app.id
            if let current = newest[id] {
                if stamp(installation) > stamp(current) { newest[id] = installation }
            } else {
                newest[id] = installation
                order.append(id)
            }
        }
        // An installation started here after the library loaded is not in it yet.
        for id in live.keys.sorted() where newest[id] == nil {
            newest[id] = live[id]
            order.append(id)
        }

        var inProgress: [(rank: Int, index: Int, item: Item)] = []
        var updates: [Item] = []
        var installed: [(date: Date, index: Int, item: Item)] = []

        for (index, id) in order.enumerated() {
            guard let installation = live[id] ?? newest[id] else { continue }
            let catalogApp = catalogApps[id]

            switch installation.status {
            case .readyToInstall, .authorized, .manifestFetched:
                inProgress.append((0, index, Item(installation: installation, catalogApp: catalogApp, hasUpdate: false)))
            case .preparing:
                inProgress.append((1, index, Item(installation: installation, catalogApp: catalogApp, hasUpdate: false)))
            case .failed, .expired:
                inProgress.append((2, index, Item(installation: installation, catalogApp: catalogApp, hasUpdate: false)))
            case .delivered, .unknown:
                let hasUpdate = installation.status == .delivered && updateIsPending(installation, catalogApp)
                let item = Item(installation: installation, catalogApp: catalogApp, hasUpdate: hasUpdate)
                if hasUpdate {
                    updates.append(item)
                } else {
                    installed.append((ImportDates.parse(installation.deliveredAt) ?? .distantPast, index, item))
                }
            }
        }

        return Sections(
            inProgress: inProgress.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }.map(\.item),
            updates: updates,
            installed: installed.sorted { $0.date != $1.date ? $0.date > $1.date : $0.index < $1.index }.map(\.item)
        )
    }

    /// The catalog says an update exists, and its version is newer than the delivered one. The
    /// catalog's state is about this device's installs in general, so an older delivered build
    /// of an app whose newer build was also delivered must not offer an «update» to a lower version.
    private static func updateIsPending(_ installation: InstallationDTO, _ catalogApp: StoreApp?) -> Bool {
        guard let catalogApp, catalogApp.installState == .updateAvailable else { return false }
        guard let delivered = installation.version, !catalogApp.version.isEmpty else { return true }
        return isNewer(catalogApp.version, than: delivered)
    }

    /// Whether `candidate` is a later version than `delivered`: dot-separated numbers compared
    /// component by component, a missing component being 0 («2» equals «2.0»). A version with
    /// anything but numbers in it cannot be ordered, so any difference counts as newer.
    static func isNewer(_ candidate: String, than delivered: String) -> Bool {
        let new = candidate.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        let old = delivered.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !new.contains(nil), !old.contains(nil) else { return candidate != delivered }
        for index in 0 ..< max(new.count, old.count) {
            let lhs = index < new.count ? new[index] ?? 0 : 0
            let rhs = index < old.count ? old[index] ?? 0 : 0
            if lhs != rhs { return lhs > rhs }
        }
        return false
    }

    /// When an installation last changed; the newer of two entries for one app wins.
    private static func stamp(_ installation: InstallationDTO) -> Date {
        ImportDates.parse(installation.updatedAt) ?? ImportDates.parse(installation.deliveredAt) ?? .distantPast
    }

    // MARK: Loading

    /// Loads the library, then looks for updates in the catalog. `user` is the signed-in account:
    /// a different one starts from a clean screen.
    func reload(user: String? = nil, library: LibraryLoader, catalog: CatalogLoader) async {
        generation += 1
        let current = generation
        isLoading = true
        isIncomplete = true
        defer { if current == generation { isLoading = false } }

        if owner != user {
            owner = user
            state = .loading
            catalogApps = [:]
            loadedAt = nil
        }

        do {
            let items = try await library()
            guard current == generation else { return }
            // First load: show the library at once, updates follow. A refresh swaps both together.
            let hadContent = state.value != nil
            if !hadContent { state = .loaded(items) }

            let found = await updates(for: items, catalog: catalog)
            guard current == generation, let found else { return }
            state = .loaded(items)
            catalogApps = found
            loadedAt = now()
            isIncomplete = false
        } catch is CancellationError {
            return
        } catch {
            // A cancelled request can surface as a network error; it is not a result.
            guard current == generation, !Task.isCancelled else { return }
            let failure = LoadState<[InstallationDTO]>(error: error)
            switch failure {
            case .unauthorized, .expired:
                state = failure
                catalogApps = [:]
            default:
                // A refresh that fails keeps what is on screen.
                if state.value == nil { state = failure }
            }
        }
    }

    /// Returning to the tab: reloads when a cancelled load left it on the skeleton or without its
    /// updates, or when the last complete load is old.
    func reloadIfNeeded(user: String? = nil, library: LibraryLoader, catalog: CatalogLoader) async {
        guard !isLoading else { return }
        let isStale = loadedAt.map { now().timeIntervalSince($0) > Self.staleAfter } ?? false
        if isIncomplete || isStale {
            await reload(user: user, library: library, catalog: catalog)
        }
    }

    /// Pages through the catalog (newest updates first) until every delivered app was seen, the
    /// list ends, or `maxCatalogPages`. Nil when cancelled; a failed page ends the search with
    /// what was found.
    private func updates(for items: [InstallationDTO], catalog: CatalogLoader) async -> [String: StoreApp]? {
        let delivered = Set(items.filter { $0.status == .delivered }.map(\.app.id))
        guard !delivered.isEmpty else { return [:] }
        let wanted = Set(items.map(\.app.id))

        var found: [String: StoreApp] = [:]
        var remaining = delivered
        for page in 1...Self.maxCatalogPages {
            do {
                let result = try await catalog(page)
                for summary in result.apps where wanted.contains(summary.id) && found[summary.id] == nil {
                    found[summary.id] = StoreApp(summary)
                }
                remaining.subtract(result.apps.map(\.id))
                if remaining.isEmpty || !result.hasMore { break }
            } catch {
                if Task.isCancelled { return nil }
                break
            }
        }
        return found
    }
}

extension StoreApp {
    /// The same app in another install state. `installState` is a `let` in Core, so this copies every
    /// field by hand: a field added to StoreApp must be added here too (package 6B: make it `var`).
    func withInstallState(_ state: InstallState) -> StoreApp {
        var copy = StoreApp(
            id: id, name: name, subtitle: subtitle, category: category, developer: developer,
            description: description, whatsNew: whatsNew, version: version, ageRating: ageRating, size: size,
            systemImage: systemImage, artwork: artwork, screenshotTitles: screenshotTitles,
            installState: state, iconURL: iconURL, featureImageURL: featureImageURL, screenshots: screenshots,
            minIOSVersion: minIOSVersion, supportURL: supportURL, privacyURL: privacyURL, publisherURL: publisherURL
        )
        copy.buildNumber = buildNumber
        copy.updatedAt = updatedAt
        copy.addedAt = addedAt
        copy.downloads = downloads
        copy.shareURL = shareURL
        copy.versions = versions
        copy.related = related
        copy.moreFromPublisher = moreFromPublisher
        return copy
    }
}
