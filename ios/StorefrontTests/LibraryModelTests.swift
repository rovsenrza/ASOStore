import Foundation
import Testing
@testable import Storefront

/// «Мои приложения»: the sections, one row per app, and update detection from the catalog.
@MainActor
@Suite("Library model")
struct LibraryModelTests {
    private let tempo = "01m3d8a1q0521g346m7bq9a4yw"
    private let pixelWeather = "01m3d8a1pyhaxpr1f9h6n86wv1"
    private let orbitMail = "01m3d8a1q92df5bd93gb9b5q2p"
    private let habitGarden = "01m3d8a1q2dp7bnm9mb9byagtv"
    private let frame = "01m3d8a1q4pka379a0fcr1j6vn"

    private func rawLibrary() async throws -> [InstallationDTO] {
        try await APIClient.stubbed(StubTransport(body: Fixtures.data("library-demo"))).get("/library", as: [InstallationDTO].self).data
    }

    /// The demo library with Habit Garden delivered at 1.5, older than the catalog's 1.9.
    private func library() async throws -> [InstallationDTO] {
        try await rawLibrary().map { item in
            guard item.app.id == habitGarden else { return item }
            return InstallationDTO(
                id: item.id, status: item.status, statusReason: item.statusReason, app: item.app, version: "1.5",
                buildNumber: item.buildNumber, preparation: item.preparation, deliveredAt: item.deliveredAt, updatedAt: item.updatedAt
            )
        }
    }

    private func catalog() async throws -> [AppSummaryDTO] {
        try await APIClient.stubbed(StubTransport(body: Fixtures.data("apps-list"))).get("/apps", as: [AppSummaryDTO].self).data
    }

    private func apps(_ summaries: [AppSummaryDTO]) -> [String: StoreApp] {
        Dictionary(uniqueKeysWithValues: summaries.map { ($0.id, StoreApp($0)) })
    }

    private func installation(
        _ appID: String, _ status: InstallationStatus, name: String = "App", version: String? = "1.0",
        delivered: String? = nil, updated: String? = nil
    ) -> InstallationDTO {
        InstallationDTO(
            id: "installation-\(appID)-\(version ?? "none")-\(status.rawValue)", status: status, statusReason: nil,
            app: .init(id: appID, name: name, iconUrl: nil), version: version, buildNumber: nil,
            preparation: .init(stage: nil, progress: status == .preparing ? 0.4 : nil),
            deliveredAt: delivered, updatedAt: updated
        )
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0 ..< 500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    private func ids(_ items: [LibraryModel.Item]) -> [String] {
        items.map(\.id)
    }

    /// Serves the catalog fixture in pages of `size`, recording which pages were asked for.
    private final class Pages {
        var requested: [Int] = []
        let summaries: [AppSummaryDTO]
        let size: Int
        init(_ summaries: [AppSummaryDTO], size: Int) {
            self.summaries = summaries
            self.size = size
        }

        func page(_ number: Int) -> CatalogPage {
            requested.append(number)
            let start = (number - 1) * size
            let slice = start < summaries.count ? Array(summaries[start ..< min(start + size, summaries.count)]) : []
            return CatalogPage(apps: slice, total: summaries.count, hasMore: start + size < summaries.count)
        }
    }

    // MARK: Sections

    @Test func sectionsFollowTheStatuses() async throws {
        let library = try await library()
        let sections = LibraryModel.sections(library: library, catalogApps: apps(try await catalog()))

        // Ready first, then preparing, then failed.
        #expect(ids(sections.inProgress) == [tempo, pixelWeather, orbitMail])
        #expect(ids(sections.updates) == [habitGarden])
        #expect(ids(sections.installed) == [frame])
        #expect(sections.updates.first?.app.installState == .updateAvailable)
        #expect(sections.installed.first?.app.installState == .delivered)
    }

    @Test func aDeliveredAppWithoutACatalogEntryIsInstalled() async throws {
        let sections = LibraryModel.sections(library: try await library(), catalogApps: [:])

        #expect(sections.updates.isEmpty)
        #expect(Set(ids(sections.installed)) == [habitGarden, frame])
        #expect(sections.installed.allSatisfy { $0.routeApp.isPlaceholder })
    }

    @Test func installedAppsAreNewestFirst() {
        let sections = LibraryModel.sections(library: [
            installation("a", .delivered, delivered: "2026-10-01T10:00:00Z"),
            installation("b", .delivered, delivered: "2026-11-01T10:00:00Z"),
            installation("c", .delivered, delivered: nil),
        ])

        #expect(ids(sections.installed) == ["b", "a", "c"])
    }

    @Test func theLiveInstallationDecidesTheSection() async throws {
        let library = try await library()
        // The customer tapped «Обновить» on Habit Garden and Frame in this session; Tempo was installed.
        let live = [
            habitGarden: installation(habitGarden, .preparing, version: "2.1"),
            frame: installation(frame, .failed, version: "3.1.0"),
            tempo: installation(tempo, .delivered, version: "2.4.0", delivered: "2026-11-27T09:00:00Z"),
        ]
        let sections = LibraryModel.sections(library: library, live: live, catalogApps: apps(try await catalog()))

        // Preparing before failed, each in library order.
        #expect(ids(sections.inProgress) == [pixelWeather, habitGarden, orbitMail, frame])
        #expect(sections.updates.isEmpty)
        #expect(ids(sections.installed) == [tempo])
    }

    @Test func anInstallationStartedHereAppearsBeforeTheLibraryKnowsIt() async throws {
        let live = ["fresh": installation("fresh", .preparing)]
        let sections = LibraryModel.sections(library: [], live: live)

        #expect(ids(sections.inProgress) == ["fresh"])
    }

    @Test func aDeliveredVersionThatIsAlreadyTheLatestHasNoUpdate() async throws {
        var summaries = try await catalog()
        summaries = summaries.filter { $0.id == habitGarden }
        let catalogApp = try #require(apps(summaries)[habitGarden])
        let library = [installation(habitGarden, .delivered, version: catalogApp.version, delivered: "2026-11-14T12:00:40Z")]

        let sections = LibraryModel.sections(library: library, catalogApps: [habitGarden: catalogApp])

        #expect(sections.updates.isEmpty)
        #expect(ids(sections.installed) == [habitGarden])
    }

    // MARK: Versions

    @Test func aDeliveredVersionAheadOfTheCatalogHasNoUpdate() async throws {
        // Habit Garden: delivered 2.0.0, the catalog's latest is 1.9.
        let sections = LibraryModel.sections(library: try await rawLibrary(), catalogApps: apps(try await catalog()))

        #expect(sections.updates.isEmpty)
        #expect(ids(sections.installed).contains(habitGarden))
    }

    @Test(arguments: [
        ("1.9", "2.0.0", false),
        ("1.10", "1.9", true),
        ("1.9", "1.9", false),
        ("2", "2.0.0", false),
        ("2.0.1", "2.0", true),
        ("2.0", "2.0.1", false),
        ("2.0-beta", "2.0", true),
        ("2.0", "2.0", false),
    ])
    func comparesVersionsByNumber(candidate: String, delivered: String, isNewer: Bool) {
        #expect(LibraryModel.isNewer(candidate, than: delivered) == isNewer)
    }

    // MARK: One row per app

    @Test func anAppListedTwiceIsOneRowWithTheNewestInstallation() async throws {
        let library = try await library()
        #expect(library.filter { $0.app.id == frame }.count == 2)

        for order in [library, Array(library.reversed())] {
            let sections = LibraryModel.sections(library: order)
            let all = sections.inProgress + sections.updates + sections.installed
            #expect(all.count == Set(all.map(\.id)).count)
            let row = try #require(all.first { $0.id == frame })
            #expect(row.installation.version == "3.1.0")
        }
    }

    // MARK: Loading

    @Test func updateDetectionComesFromACatalogPage() async throws {
        let library = try await library()
        let pages = Pages(try await catalog(), size: 50)
        let model = LibraryModel()

        await model.reload(library: { library }, catalog: { pages.page($0) })

        let sections = model.sections()
        #expect(ids(sections.updates) == [habitGarden])
        #expect(model.catalogApps[habitGarden]?.installState == .updateAvailable)
        #expect(pages.requested == [1])
    }

    @Test func aCatalogFailureLeavesTheLibraryVisible() async throws {
        let library = try await library()
        let model = LibraryModel()

        await model.reload(library: { library }, catalog: { _ in throw APIError(code: .offline) })

        let sections = model.sections()
        #expect(model.state.value?.count == library.count)
        #expect(sections.updates.isEmpty)
        #expect(Set(ids(sections.installed)) == [habitGarden, frame])
        #expect(ids(sections.inProgress) == [tempo, pixelWeather, orbitMail])
    }

    @Test func pagingStopsOnceEveryDeliveredAppWasSeen() async throws {
        let library = try await library()
        // Fixture order: Focus Notes, Pixel Weather | Tempo, Habit Garden | Frame, Neon Drift | …
        let pages = Pages(try await catalog(), size: 2)
        let model = LibraryModel()

        await model.reload(library: { library }, catalog: { pages.page($0) })

        #expect(pages.requested == [1, 2, 3])
        #expect(ids(model.sections().updates) == [habitGarden])
    }

    @Test func pagingStopsAtTheEndOfTheListOrAfterSixPages() async throws {
        let library = [installation("missing", .delivered)]
        let summaries = try await catalog()

        let short = Pages(summaries, size: 5)
        await LibraryModel().reload(library: { library }, catalog: { short.page($0) })
        #expect(short.requested == [1, 2, 3])

        let long = Pages(summaries, size: 1)
        await LibraryModel().reload(library: { library }, catalog: { long.page($0) })
        #expect(long.requested == [1, 2, 3, 4, 5, 6])
    }

    @Test func theCatalogIsNotAskedWhenNothingIsDelivered() async throws {
        let library = [installation(tempo, .readyToInstall)]
        let pages = Pages(try await catalog(), size: 50)

        await LibraryModel().reload(library: { library }, catalog: { pages.page($0) })

        #expect(pages.requested.isEmpty)
    }

    @Test func aLibraryFailureIsAScreenState() async {
        let model = LibraryModel()

        let empty = Pages([], size: 1)
        await model.reload(library: { throw APIError(code: .offline) }, catalog: { empty.page($0) })
        guard case .offline = model.state else { Issue.record("expected offline, got \(model.state)"); return }

        await model.reload(library: { throw APIError(code: .unauthenticated) }, catalog: { empty.page($0) })
        guard case .unauthorized = model.state else { Issue.record("expected unauthorized, got \(model.state)"); return }
    }

    @Test func aFailedRefreshKeepsWhatIsOnScreen() async throws {
        let library = try await library()
        let pages = Pages(try await catalog(), size: 50)
        let model = LibraryModel()
        await model.reload(library: { library }, catalog: { pages.page($0) })

        await model.reload(library: { throw APIError(code: .offline) }, catalog: { pages.page($0) })

        #expect(model.state.value?.count == library.count)
    }

    @Test func signingOutShowsTheSignInState() async throws {
        let library = try await library()
        let model = LibraryModel()
        await model.reload(user: "u1", library: { library }, catalog: { _ in throw APIError(code: .offline) })

        await model.reload(user: nil, library: { throw APIError(code: .unauthenticated) }, catalog: { _ in throw APIError(code: .offline) })

        guard case .unauthorized = model.state else { Issue.record("expected unauthorized, got \(model.state)"); return }
        #expect(model.sections().isEmpty)
    }

    @Test func returningToTheTabReloadsWhenTheCatalogPassWasCancelled() async throws {
        let library = try await library()
        let model = LibraryModel()
        var loads = 0
        let loader: LibraryModel.LibraryLoader = { loads += 1; return library }
        let pages = Pages(try await catalog(), size: 50)

        // The customer opens an app page while the catalog is loading: the load is cancelled.
        let task = Task {
            await model.reload(library: loader, catalog: { _ in
                try await Task.sleep(for: .seconds(60))
                return pages.page(1)
            })
        }
        try await waitUntil { model.state.value != nil }
        task.cancel()
        await task.value

        #expect(model.state.value != nil)
        #expect(model.sections().updates.isEmpty)
        #expect(model.isIncomplete)

        await model.reloadIfNeeded(library: loader, catalog: { pages.page($0) })

        #expect(loads == 2)
        #expect(ids(model.sections().updates) == [habitGarden])
        #expect(!model.isIncomplete)
    }

    @Test func returningToTheTabReloadsOnlyWhenStale() async throws {
        let library = try await library()
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let model = LibraryModel(now: { clock })
        var loads = 0
        let loader: LibraryModel.LibraryLoader = { loads += 1; return library }
        let catalog: LibraryModel.CatalogLoader = { _ in CatalogPage(apps: [], total: 0, hasMore: false) }

        await model.reload(library: loader, catalog: catalog)
        #expect(loads == 1)

        clock.addTimeInterval(60)
        await model.reloadIfNeeded(library: loader, catalog: catalog)
        #expect(loads == 1)

        clock.addTimeInterval(LibraryModel.staleAfter)
        await model.reloadIfNeeded(library: loader, catalog: catalog)
        #expect(loads == 2)
    }
}
