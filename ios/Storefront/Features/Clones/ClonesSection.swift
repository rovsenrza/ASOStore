import SwiftUI

/// «Клоны» on the app page, directly under the install button: this device's clones of the app, each
/// with the same install button as the app's own, and «Создать клон». Shown only for an app the
/// server allows to clone (`clones_enabled`) that is on this device.
struct ClonesSection: View {
    let app: StoreApp
    /// Side margin of the page (see `AppDetailLayout.sideInset`).
    let inset: CGFloat

    @StateObject private var store: CloneStore
    @EnvironmentObject private var router: AppRouter
    @Environment(\.apiClient) private var apiClient
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var sheet: CloneSheetMode?
    @State private var prompt: EligibilityPrompt?
    @State private var showsPrompt = false

    init(app: StoreApp, service: any CloneService, inset: CGFloat) {
        self.app = app
        self.inset = inset
        _store = StateObject(wrappedValue: CloneStore(appID: app.id, appName: app.name, service: service))
    }

    var body: some View {
        Group {
            if case .failed(let error) = store.state, CloneError.hidesSection(error) {
                EmptyView()
            } else {
                content
            }
        }
        .task {
            await store.resume()
            #if DEBUG
            await runDemoHooks()
            #endif
        }
        .onDisappear { store.stop() }
        .onChangeCompat(of: scenePhase) { phase in
            if phase == .active { Task { await store.resume() } }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: AppSpacing.cozy) {
            SectionHeader("Клоны")
            switch store.state {
            case .loading:
                card { skeletonRows }
            case .loaded:
                card {
                    ForEach(store.clones) { clone in
                        row(clone)
                        RowSeparator(iconSize: IconSize.small)
                    }
                    createRow
                }
                notes
            case .failed(let error) where CloneError.blocksCreating(error):
                Text(CloneError.message(for: error))
                    .font(.meta)
                    .foregroundStyle(.secondary)
            default:
                InlineBanner(systemImage: "exclamationmark.circle", title: "Не удалось загрузить клоны") {
                    Button("Повторить") { Task { await store.load() } }
                        .buttonStyle(.capsule(.tinted))
                }
            }
        }
        .padding(.horizontal, inset)
        .accessibilityIdentifier("clones-section")
        .sheet(item: $sheet) { mode in
            CloneSheet(mode: mode, app: app, store: store)
        }
        .alert(prompt?.alertTitle ?? "", isPresented: $showsPrompt) {
            Button("Подробнее") { router.sheet = .account }
            Button("OK", role: .cancel) {}
        } message: {
            Text(prompt?.explanation ?? "")
        }
    }

    // MARK: Card

    /// The card is `surface`; its tinted buttons sit on `canvas` so the accent text keeps its contrast.
    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) {
            content()
        }
        .padding(.horizontal, AppSpacing.standard)
        .background(AppPalette.surface, in: AppRadius.shape(AppRadius.card))
        .environment(\.installButtonOnSurface, true)
    }

    private func row(_ clone: AppClone) -> some View {
        let status: RowStatus? = if case .updateAvailable = clone.installState {
            RowStatus(text: "Доступно обновление", tone: .neutral)
        } else {
            RowStatus.live(for: clone.installState)
        }
        return AppRowLayout(
            title: clone.name,
            status: status,
            iconSize: IconSize.small
        ) {
            CloneIconView(clone: clone, app: app, size: IconSize.small)
        } trailing: {
            InstallButton(
                state: clone.installState,
                isBusy: store.busy.contains(clone.id),
                subject: clone.name
            ) {
                tap(clone)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { sheet = .edit(clone) }
        .accessibilityAction(named: "Изменить клон") { sheet = .edit(clone) }
        .accessibilityIdentifier("clone-row-\(clone.number)")
    }

    private var createRow: some View {
        Button {
            sheet = .create
        } label: {
            HStack(spacing: AppSpacing.cozy) {
                Image(systemName: "plus")
                    .font(.body.weight(.semibold))
                    .frame(width: IconSize.small, alignment: .center)
                    .accessibilityHidden(true)
                Text("Создать клон")
                    .font(.rowTitle)
                Spacer(minLength: 0)
            }
            .foregroundStyle(AppPalette.accent)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle())
        .accessibilityIdentifier("clone-create")
    }

    private var skeletonRows: some View {
        VStack(spacing: 0) {
            ForEach(0..<2, id: \.self) { _ in
                HStack(spacing: AppSpacing.cozy) {
                    AppRadius.shape(AppRadius.icon(IconSize.small))
                        .frame(width: IconSize.small, height: IconSize.small)
                    Capsule().frame(width: 140, height: 14)
                    Spacer(minLength: 0)
                    Capsule().frame(width: 92, height: 32)
                }
                .frame(minHeight: 60)
            }
        }
        .foregroundStyle(AppPalette.fill)
        .shimmering()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Загрузка клонов")
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: AppSpacing.compact) {
            Text("Отдельные копии со своими аккаунтами. Уведомления в клонах не приходят.")
                .font(.meta)
                .foregroundStyle(.secondary)
            if let error = store.actionError {
                Text(CloneError.message(for: error))
                    .font(.meta)
                    .foregroundStyle(AppPalette.negative)
                    .accessibilityIdentifier("clones-error")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Actions

    private func tap(_ clone: AppClone) {
        if case .notEligible(let reason) = clone.installState {
            switch EligibilityPrompt(reason: reason) {
            case .signIn:
                router.sheet = .account
            case .renew:
                if let url = apiClient.environment.renewURL { openURL(url) }
            case let other:
                prompt = other
                showsPrompt = true
            }
            return
        }
        Task { await store.act(on: clone) }
    }

    #if DEBUG
    /// `-demoCloneSheet` and `-demoCloneCreate` (see `CloneDemoHooks`).
    private func runDemoHooks() async {
        switch CloneDemoHooks.value("-demoCloneSheet") {
        case "create": sheet = .create
        case "edit": if let first = store.clones.first { sheet = .edit(first) }
        default: break
        }
        if CloneDemoHooks.has("-demoCloneCreate") {
            _ = try? await store.create(name: store.suggestedName, icon: nil)
        }
    }
    #endif
}
