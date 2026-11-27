import SwiftUI

/// App page (redesign spec §4.5). Opens at once with the summary the list already had and fills in
/// the full detail from the API (description, release notes, screenshots, related apps); the long
/// part shows a skeleton until then. Opened from a link it knows only the ID, so the header is a
/// skeleton too. The navigation bar is the system's: inline, with the app's icon and name fading in
/// once the header has scrolled away.
struct AppDetailView: View {
    @Environment(\.catalog) private var catalog
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.cloneService) private var cloneService
    @EnvironmentObject private var installations: InstallationCoordinator
    @State private var app: StoreApp
    /// The detail response has arrived (fresh or from the offline cache).
    @State private var hasDetail = false
    @State private var loadError: APIError?
    @State private var isStale = false
    /// The header's install button has scrolled under the navigation bar: the bar's title and the
    /// install bar at the bottom take over.
    @State private var headerHidden = false
    /// Bottom edge of the navigation bar, in window coordinates.
    @State private var barBottom: CGFloat = 0
    @State private var width: CGFloat = 0
    @State private var viewer: ScreenshotSelection?
    /// The clones section has been shown on this page.
    @State private var clonesShown = false
    /// Bumped by the header's «Клон» button.
    @State private var cloneRequest = 0
    /// Why «Клон» can't open the sheet here, shown as an alert.
    @State private var cloneUnavailable: String?
    @Namespace private var screenshotZoom

    init(app: StoreApp) {
        _app = State(initialValue: app)
    }

    /// The clones section needs a service, the server's `clones_enabled` and the app on this device.
    /// Once shown on this page it stays: the app itself going to `preparing` (an update or reinstall) must
    /// not destroy the section's store, which holds the clones' polling and pending installs.
    private var clonesService: (any CloneService)? {
        guard hasDetail, let cloneService, CloneFeature.clonesEnabled(for: app),
              clonesShown || CloneFeature.isOnThisDevice(installations.state(for: app)) else { return nil }
        return cloneService
    }

    var body: some View {
        let inset = AppDetailLayout.sideInset(for: width)
        let bar = barBottom
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: AppSpacing.generous) {
                    if let banner = app.featureImageURL {
                        DetailHeroBanner(url: banner)
                            .padding(.bottom, -AppSpacing.section)
                    }
                    sections(inset: inset, barBottom: bar)
                }
                .padding(.bottom, AppSpacing.generous)
            }
            #if DEBUG
            // `-demoDetailScroll shots|about|info|related`: scrolls there once the detail has arrived and laid out.
            .task(id: hasDetail) {
                guard hasDetail, let target = CloneDemoHooks.value("-demoDetailScroll") else { return }
                try? await Task.sleep(for: .milliseconds(900))
                proxy.scrollTo(target, anchor: .top)
            }
            #endif
        }
        .scrollIndicators(.hidden)
        // The artwork runs up under the status bar, as on the App Store.
        .ignoresSafeArea(edges: app.featureImageURL == nil ? [] : .top)
        .topScrollEdgeEffectHidden(app.featureImageURL != nil && !headerHidden)
        .background(AppPalette.canvas)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width = $0 }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.safeAreaInsets.top
        } action: { barBottom = $0 }
        .safeAreaInset(edge: .bottom) {
            if headerHidden, !app.isPlaceholder {
                InstallBar(app: app)
                    .padding(.horizontal, AppSpacing.standard)
                    .padding(.bottom, AppSpacing.compact)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChangeCompat(of: clonesService != nil, initial: true) { shown in
            if shown { clonesShown = true }
        }
        .navigationBarTitleDisplayMode(.inline)
        // Over the artwork the bar is clear, as on the App Store; it comes back once the header scrolls away.
        .toolbarBackground(app.featureImageURL != nil && !headerHidden ? .hidden : .automatic, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                barTitle
            }
        }
        .alert("Клон", isPresented: Binding(get: { cloneUnavailable != nil }, set: { if !$0 { cloneUnavailable = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(cloneUnavailable ?? "")
        }
        .fullScreenCover(item: $viewer) { selection in
            ScreenshotViewer(urls: app.screenshots, selection: selection.index)
                .zoomTransition(sourceID: selection.index, in: screenshotZoom, enabled: !reduceMotion)
        }
        // Coming back from a related app must not reload and re-animate the page (bug 15).
        .task {
            guard !hasDetail || isStale else { return }
            await load()
        }
        .refreshable { await load() }
    }

    /// Icon and name in the bar, shown only after the header is gone; the header already says them to VoiceOver.
    private var barTitle: some View {
        HStack(spacing: AppSpacing.compact) {
            AppIconView(app: app, size: IconSize.inline)
            Text(app.name)
                .font(.rowSubtitle.weight(.semibold))
                .lineLimit(1)
        }
        .opacity(headerHidden && !app.isPlaceholder ? 1 : 0)
        .animation(.detailReveal(reduceMotion: reduceMotion), value: headerHidden)
        .accessibilityHidden(true)
    }

    // MARK: Sections

    private func sections(inset: CGFloat, barBottom: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.generous) {
            VStack(alignment: .leading, spacing: AppSpacing.cozy) {
                if isStale {
                    StaleDataBanner()
                }
                header(barBottom: barBottom)
                if let loadError {
                    AppDetailErrorNotice(error: loadError, appIsUnknown: app.isPlaceholder) {
                        Task { await retry() }
                    }
                }
            }
            .padding(.horizontal, inset)

            if !app.isPlaceholder {
                AppDetailFacts(app: app, inset: inset)
            }

            if let clonesService {
                ClonesSection(app: app, service: clonesService, inset: inset, createRequest: cloneRequest)
            }

            if hasDetail {
                AppDetailScreenshots(app: app, inset: inset, zoomNamespace: screenshotZoom, viewer: $viewer)
                    .id("shots")
                Group {
                    AppDetailAbout(app: app)
                        .id("about")
                    AppDetailWhatsNew(app: app)
                    AppDetailInfo(app: app)
                        .id("info")
                }
                .padding(.horizontal, inset)
                if app.hasKnownDeveloper {
                    AppShelf(title: "Другие приложения разработчика", apps: app.moreFromPublisher, source: "detail-publisher", inset: inset)
                }
                AppShelf(title: "Вам также может понравиться", apps: app.related, source: "detail-related", inset: inset)
                    .id("related")
            } else if loadError == nil {
                AppDetailSkeleton()
                    .padding(.horizontal, inset)
                    .transition(.opacity)
            } else if !app.isPlaceholder {
                // The request failed and nothing is cached: show what the list already knew.
                AppDetailInfo(app: app)
                    .padding(.horizontal, inset)
            }
        }
    }

    @ViewBuilder
    private func header(barBottom: CGFloat) -> some View {
        Group {
            if app.isPlaceholder {
                AppDetailHeaderSkeleton(isLoading: loadError == nil)
            } else {
                AppDetailHeader(app: app, onClone: { requestClone() })
            }
        }
        .onGeometryChange(for: Bool.self) { proxy in
            // The header's bottom edge, which is the install button's, has gone under the bar.
            barBottom > 0 && proxy.frame(in: .global).maxY < barBottom
        } action: { hidden in
            withAnimation(.detailReveal(reduceMotion: reduceMotion)) { headerHidden = hidden }
        }
    }

    // MARK: Clones

    /// «Клон» is always on the page; when the sheet can't open yet it says why.
    private func requestClone() {
        if clonesService != nil {
            cloneRequest += 1
        } else if !CloneFeature.isOnThisDevice(installations.state(for: app)) {
            cloneUnavailable = "Сначала установите приложение — клон создаётся из установленной копии."
        } else {
            cloneUnavailable = "Клоны для этого приложения пока недоступны на этом iPhone."
        }
    }

    // MARK: Loading

    private func load() async {
        #if DEBUG
        // `-demoDetailHold`: never finish loading, to show the skeletons.
        if CloneDemoHooks.has("-demoDetailHold") { return }
        #endif
        do {
            let detail = try await catalog.app(id: app.id)
            withAnimation(.detailReveal(reduceMotion: reduceMotion)) {
                app = StoreApp(detail.value)
                #if DEBUG
                // `-mockScreenshots`: the mock catalog has no screenshots; show the illustrative ones.
                if app.screenshots.isEmpty, ProcessInfo.processInfo.arguments.contains("-mockScreenshots") {
                    app.screenshotTitles = MockCatalog.featured.screenshotTitles
                }
                #endif
                hasDetail = true
                isStale = detail.isStale
                loadError = nil
            }
        } catch is CancellationError {
            return
        } catch let error as APIError {
            loadError = error
        } catch {
            loadError = APIError(code: .internal)
        }
    }

    /// «Повторить»: the notice gives way to the skeleton while the request runs again.
    private func retry() async {
        loadError = nil
        await load()
    }
}

#if DEBUG
#Preview {
    NavigationStack {
        AppDetailView(app: MockCatalog.featured)
    }
    .previewEnvironment()
}

#Preview("По ссылке") {
    NavigationStack {
        AppDetailView(app: .loading(id: "focus-notes"))
    }
    .previewEnvironment()
}
#endif
