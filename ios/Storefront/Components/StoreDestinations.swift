import SwiftUI

extension View {
    /// Pushed screens shared by every tab.
    func storeDestinations() -> some View {
        navigationDestination(for: AppRoute.self) { route in
            AppPage(route: route)
        }
        .navigationDestination(for: StoreCategory.self) { category in
            CategoryAppsView(category: category)
        }
        .navigationDestination(for: AppListRoute.self) { route in
            AppListView(route: route)
        }
    }
}

/// The app page, zooming out of the element that opened it.
private struct AppPage: View {
    let route: AppRoute
    @Environment(\.zoomNamespace) private var zoom

    var body: some View {
        AppDetailView(app: route.app)
            .zoomDestination(route, in: zoom)
    }
}
