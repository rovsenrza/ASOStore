import SwiftUI

/// Мои приложения: what needs the customer now, what can be updated, what is on this iPhone,
/// and how to add a file of their own (redesign spec §4.4). «На этом iPhone» is honest about what
/// the server knows: iOS does not report whether an install finished (IMPLEMENTATION_PLAN G13),
/// so «загружено» means the file was delivered.
struct ManagerView: View {
    @Environment(\.apiClient) private var api
    @Environment(\.catalog) private var catalog
    @EnvironmentObject private var installations: InstallationCoordinator
    @EnvironmentObject private var imports: ImportCenter
    @EnvironmentObject private var session: SessionStore
    @EnvironmentObject private var router: AppRouter
    @StateObject private var model = LibraryModel()
    @Namespace private var zoom
    /// Gates the reload on return to the tab: the first appearance is `.task`'s job.
    @State private var appearedOnce = false

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: AppSpacing.generous) {
                    if offersImports {
                        ManagerImportCards()
                            .padding(.top, AppSpacing.compact)
                    }
                    library
                    if offersImports, !(imports.uploads.isEmpty && imports.visibleImports.isEmpty) {
                        importSection
                    }
                }
                .padding(.bottom, AppSpacing.generous)
            }
            .storeScreen("Мои приложения")
            .refreshable {
                await reload()
                // Also look again at installations polling gave up on.
                await installations.resume()
            }
            // The library belongs to the account: reload when someone signs in or out.
            .task(id: session.user?.id) { await reload() }
            .onAppear {
                markReadySeen()
                if appearedOnce {
                    Task { await reloadIfNeeded() }
                }
                appearedOnce = true
            }
            // A build that becomes ready while the customer is looking at the list is seen already.
            .onChangeCompat(of: installations.pendingNotifications.count) { _ in markReadySeen() }
            .environment(\.zoomNamespace, zoom)
            .storeDestinations()
            .alert("Импорт", isPresented: Binding(
                get: { imports.message != nil },
                set: { if !$0 { imports.message = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(imports.message ?? "")
            }
            .alert("Импортировать приложение?", isPresented: Binding(
                get: { imports.incomingFile != nil },
                set: { if !$0, imports.incomingFile != nil { imports.declineIncomingFile() } }
            )) {
                Button("Импортировать") { imports.acceptIncomingFile() }
                Button("Отмена", role: .cancel) { imports.declineIncomingFile() }
            } message: {
                Text("«\(imports.incomingFile?.lastPathComponent ?? "")» будет загружен на сервер, проверен и подписан для вашего iPhone. Вы подтверждаете, что имеете право устанавливать это приложение.")
            }
        }
    }

    // MARK: Library

    @ViewBuilder
    private var library: some View {
        switch model.state {
        case .loading:
            LibrarySkeleton()
        case .loaded:
            let sections = model.sections(live: installations.appInstallations)
            if sections.isEmpty {
                emptyLibrary
            } else {
                LibrarySections(sections: sections)
                    .animation(Motion.state, value: sections.layout)
            }
        case .empty, .offline, .unauthorized, .expired, .failed:
            StateContainerView(state: model.state, retry: { Task { await reload() } }) { _ in EmptyView() }
                .frame(minHeight: 360, alignment: .top)
        }
    }

    private var emptyLibrary: some View {
        UnavailableView(
            title: "Пока ничего не установлено",
            systemImage: "arrow.down.app",
            description: "Найдите приложение в каталоге. Оно появится здесь вместе с обновлениями."
        ) {
            Button("Открыть каталог") { router.selectedTab = .catalog }
                .buttonStyle(.capsule(.filled))
        }
        .frame(minHeight: 280)
    }

    // MARK: Imports

    /// Signed out or expired: the library says «Войти», and there is nothing to import into.
    private var offersImports: Bool {
        switch model.state {
        case .unauthorized, .expired: false
        default: true
        }
    }

    private var importSection: some View {
        VStack(alignment: .leading, spacing: AppSpacing.cozy) {
            SectionHeader("Мои импорты")
                .padding(.horizontal, AppSpacing.standard)
            ManagerImportsSection()
        }
    }

    // MARK: Loading

    private func reload() async {
        async let importsRefreshed: Void = imports.refresh()
        await model.reload(user: session.user?.id, library: fetchLibrary, catalog: fetchCatalogPage)
        await importsRefreshed
    }

    private func reloadIfNeeded() async {
        await model.reloadIfNeeded(user: session.user?.id, library: fetchLibrary, catalog: fetchCatalogPage)
    }

    private func fetchLibrary() async throws -> [InstallationDTO] {
        #if DEBUG
        // `-mockScenario empty` has no empty library of its own (the fixture is shared).
        if MockTransport.Scenario.fromLaunchArguments() == .empty { return [] }
        #endif
        return try await PreparationRepository(api: api).library()
    }

    private func fetchCatalogPage(_ page: Int) async throws -> CatalogPage {
        try await catalog.list(kind: .all, category: nil, sort: .updated, page: page, perPage: LibraryModel.catalogPageSize)
    }

    /// Arriving on the tab marks the ready builds as seen: the tab badge clears, the rows stay.
    private func markReadySeen() {
        guard router.selectedTab == .manager else { return }
        let ready = installations.pendingNotifications.map(\.id)
        if !ready.isEmpty {
            installations.clearNotifications(ready)
        }
    }
}

// MARK: - Sections

private struct LibrarySections: View {
    let sections: LibraryModel.Sections

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.generous) {
            section("В процессе", .inProgress, sections.inProgress)
            section("Обновления", .updates, sections.updates)
            section("На этом iPhone", .installed, sections.installed)
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ group: LibraryModel.Group, _ items: [LibraryModel.Item]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: AppSpacing.cozy) {
                SectionHeader(title, count: items.count)
                    .padding(.horizontal, AppSpacing.standard)
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        LibraryRow(item: item, group: group)
                        if index < items.count - 1 {
                            RowSeparator()
                        }
                    }
                }
                .padding(.horizontal, AppSpacing.standard)
            }
        }
    }
}

/// One app: the icon and text open its page, the button acts without navigating.
private struct LibraryRow: View {
    let item: LibraryModel.Item
    let group: LibraryModel.Group
    @Environment(\.zoomNamespace) private var zoom
    @EnvironmentObject private var installations: InstallationCoordinator

    private var app: StoreApp { item.app }
    private var route: AppRoute { AppRoute(item.routeApp, from: "library") }

    var body: some View {
        AppRowLayout(
            title: app.name,
            subtitle: lines.subtitle,
            status: RowStatus.live(for: installations.state(for: app)),
            meta: lines.meta
        ) {
            AppIconView(app: app, size: IconSize.row)
                .zoomSource(route, in: zoom)
        } trailing: {
            AppActionButton(app: app)
        }
        .opens(route)
    }

    /// The version and the date on two lines: «Версия 1.0.0 · загружено 30 сент.» does not fit the
    /// 185 pt text column on one, and a meta line is never cut short. A row with a status shows
    /// neither (the status replaces the subtitle, and the version is not news there).
    private var lines: (subtitle: String?, meta: String?) {
        switch group {
        case .inProgress:
            return (nil, nil)
        case .updates:
            guard let catalogApp = item.catalogApp else { return (nil, nil) }
            let date = catalogApp.updatedAt.map { RelativeDate.short($0) }
            return (
                catalogApp.version.isEmpty ? nil : "Версия \(catalogApp.version)",
                date.map { "Обновлено \($0)" }
            )
        case .installed:
            let date = ImportDates.parse(item.installation.deliveredAt).map(LibraryDates.delivered)
            return (item.installation.version.map { "Версия \($0)" }, date.map { "Загружено \($0)" })
        }
    }
}

private enum LibraryDates {
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.setLocalizedDateFormatFromTemplate("d MMM")
        return formatter
    }()

    /// «30 сент.».
    static func delivered(_ date: Date) -> String {
        formatter.string(from: date)
    }
}

/// The sections on their way: a title bar and four rows.
private struct LibrarySkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.cozy) {
            Capsule().fill(AppPalette.fill).frame(width: 180, height: 20).shimmering()
            SkeletonRows(count: 4)
        }
        .padding(.horizontal, AppSpacing.standard)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Загрузка")
    }
}

#Preview {
    ManagerView()
        .previewEnvironment()
}
