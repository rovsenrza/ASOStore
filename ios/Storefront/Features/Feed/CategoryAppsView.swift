import SwiftUI

/// Every published app of one category, a page at a time, in the order the customer picks.
/// The category's title is the large title; its description, when it has one, sits under it.
struct CategoryAppsView: View {
    let category: StoreCategory
    @Environment(\.catalog) private var catalog
    @StateObject private var model: CatalogListModel

    init(category: StoreCategory) {
        self.category = category
        _model = StateObject(wrappedValue: {
            let model = CatalogListModel()
            model.filter.category = category.id
            return model
        }())
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppSpacing.cozy) {
                if !category.subtitle.isEmpty {
                    Text(category.subtitle)
                        .font(.rowSubtitle)
                        .foregroundStyle(.secondary)
                }
                CatalogAppList(model: model, source: "category-\(category.id)") {
                    Task { await model.reload(catalog) }
                }
            }
            .padding(.horizontal, AppSpacing.standard)
            .padding(.bottom, AppSpacing.generous)
        }
        .background(AppPalette.canvas)
        .navigationTitle(category.title)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                SortMenu(sort: $model.filter.sort, inToolbar: true)
            }
        }
        .refreshable { await model.reload(catalog) }
        .task(id: model.filter) { await model.reload(catalog) }
    }
}
