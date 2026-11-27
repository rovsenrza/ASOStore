import SwiftUI

/// A titled list shown as columns of three rows that page sideways, with the next column
/// peeking in (redesign spec §3.3). «Все» opens the full list.
struct AppRowsSection: View {
    let title: String
    let apps: [StoreApp]
    var meta: AppRowMeta = .none
    private let rowsPerColumn = 3

    init(title: String, apps: [StoreApp], meta: AppRowMeta = .none) {
        self.title = title
        self.apps = apps
        self.meta = meta
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.cozy) {
            SectionHeader(title, seeAll: AppListRoute(title: title, apps: apps, meta: meta))
                .padding(.horizontal, AppSpacing.standard)

            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: AppSpacing.cozy) {
                    ForEach(columns.indices, id: \.self) { index in
                        VStack(spacing: 0) {
                            ForEach(Array(columns[index].enumerated()), id: \.element.id) { row, app in
                                StoreAppRow(app: app, source: title, meta: meta)
                                    .popIn(index * 3 + row)
                                if row < columns[index].count - 1 {
                                    RowSeparator()
                                }
                            }
                        }
                        .padding(.horizontal, AppSpacing.cozy)
                        .padding(.vertical, AppSpacing.compact)
                        // Each column is a soft white card on the blue-tinted canvas, like the logo's pills.
                        .background(AppPalette.surface, in: AppRadius.shape(AppRadius.card))
                        .shadow(color: AppPalette.brandDeep.opacity(0.06), radius: 10, y: 4)
                        // The next column's icons peek in.
                        .horizontalContainerWidth(margin: AppSpacing.standard) { width in columns.count > 1 ? width - 24 : width }
                    }
                }
                .scrollTargetLayoutCompat()
            }
            .viewAlignedScrolling()
            .scrollIndicators(.hidden)
            .horizontalContentMargins(AppSpacing.standard)
        }
    }

    private var columns: [[StoreApp]] {
        stride(from: 0, to: apps.count, by: rowsPerColumn).map { Array(apps[$0 ..< min($0 + rowsPerColumn, apps.count)]) }
    }
}

/// The full list behind a section title.
struct AppListRoute: Hashable {
    let title: String
    let apps: [StoreApp]
    var meta: AppRowMeta = .none
}

struct AppListView: View {
    let route: AppListRoute

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(route.apps.enumerated()), id: \.element.id) { index, app in
                    StoreAppRow(app: app, source: "all-\(route.title)", meta: route.meta)
                        .popIn(index)
                    if index < route.apps.count - 1 {
                        RowSeparator()
                    }
                }
            }
            .padding(.horizontal, AppSpacing.standard)
            .padding(.bottom, AppSpacing.generous)
        }
        .background(AppPalette.canvas)
        .navigationTitle(route.title)
        .navigationBarTitleDisplayMode(.large)
    }
}
