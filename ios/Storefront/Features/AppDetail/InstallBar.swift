import SwiftUI

/// Pinned to the bottom once the header's install button scrolls away: the app and its install
/// action in a capsule of glass. The one surface the app draws glass on (`floatingBarBackground`).
struct InstallBar: View {
    let app: StoreApp
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: AppSpacing.cozy) {
            AppIconView(app: app, size: IconSize.small)
            Text(app.name)
                .font(.rowSubtitle.weight(.semibold))
                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
            AppActionButton(app: app)
        }
        .padding(.leading, AppSpacing.compact)
        .padding(.trailing, AppSpacing.compact)
        .padding(.vertical, AppSpacing.compact)
        .floatingBarBackground()
        .frame(maxWidth: AppDetailLayout.readingWidth)
        .frame(maxWidth: .infinity)
    }
}
