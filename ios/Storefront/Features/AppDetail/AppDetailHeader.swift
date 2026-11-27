import SwiftUI

/// Top of the app page: icon, name, subtitle and publisher, then the full-width install button
/// (redesign spec §4.5). Sharing lives in the navigation bar.
struct AppDetailHeader: View {
    let app: StoreApp
    @Environment(\.dynamicTypeSize) private var typeSize

    static let iconSize = IconSize.page

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.section) {
            // At accessibility text sizes the titles go under the icon and get the full width.
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: AppSpacing.cozy))
                : AnyLayout(HStackLayout(alignment: .top, spacing: AppSpacing.standard))
            layout {
                AppIconView(app: app, size: Self.iconSize)
                titles
            }

            AppActionButton(app: app, style: .large)
        }
    }

    private var titles: some View {
        VStack(alignment: .leading, spacing: AppSpacing.tight) {
            Text(app.name)
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            if !app.subtitle.isEmpty {
                Text(app.subtitle)
                    .font(.rowSubtitle)
                    .foregroundStyle(.secondary)
            }
            developer
        }
        // Wrap instead of truncating: the name is the one thing the page must show in full.
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The publisher is a link only when the listing has a site for it.
    @ViewBuilder
    private var developer: some View {
        if !app.developer.isEmpty {
            if let url = app.publisherURL {
                Link(destination: url) {
                    Text(app.developer)
                        .font(.rowSubtitle)
                        .foregroundStyle(AppPalette.accent)
                        .multilineTextAlignment(.leading)
                        .frame(minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityHint("Открыть сайт разработчика")
            } else {
                Text(app.developer)
                    .font(.rowSubtitle)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
