import SwiftUI

/// Top of the app page, laid out like the App Store's: the icon on the left; on the right the name,
/// the subtitle and, along the icon's bottom edge, the filled install capsule and the share button.
struct AppDetailHeader: View {
    let app: StoreApp
    @Environment(\.dynamicTypeSize) private var typeSize

    static let iconSize = 118.0

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: AppSpacing.cozy))
            : AnyLayout(HStackLayout(alignment: .top, spacing: AppSpacing.standard))
        layout {
            AppIconView(app: app, size: Self.iconSize)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name)
                    .font(.title2.weight(.semibold))
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .accessibilityAddTraits(.isHeader)
                if !app.subtitle.isEmpty {
                    Text(app.subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                }
                Spacer(minLength: AppSpacing.compact)
                HStack(alignment: .center) {
                    AppActionButton(app: app)
                        .environment(\.installButtonFilled, true)
                    Spacer(minLength: AppSpacing.compact)
                    if let shareURL = app.shareURL {
                        ShareLink(item: shareURL, preview: SharePreview(app.name)) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.title3)
                                .foregroundStyle(AppPalette.accent)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel("Поделиться")
                        .accessibilityIdentifier("detail-share")
                    }
                }
            }
            .frame(minHeight: typeSize.isAccessibilitySize ? nil : Self.iconSize, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
