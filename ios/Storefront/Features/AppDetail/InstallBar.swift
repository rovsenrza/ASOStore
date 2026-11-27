import SwiftUI

/// Pinned to the bottom once the header's install button scrolls away: the app and its install
/// action in a capsule of glass. The one surface the app draws glass on (`floatingBarBackground`).
struct InstallBar: View {
    let app: StoreApp
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: AppSpacing.cozy) {
            AppIconView(app: app, size: IconSize.small)
                // On iOS 26+ the fallback's `background(_:in: Capsule())` hands the bar's capsule down as the container
                // shape, and the icon's clip follows it (a circle). A rectangle container leaves the icon's own clip alone.
                .containerShape(Rectangle())
            Text(app.name)
                .font(.rowSubtitle.weight(.semibold))
                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
            // The button keeps its full label whatever the text size; the name gives way (it wraps).
            AppActionButton(app: app)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
        }
        .padding(.leading, AppSpacing.compact)
        .padding(.trailing, AppSpacing.compact)
        .padding(.vertical, AppSpacing.compact)
        .floatingBarBackground()
        .frame(maxWidth: AppDetailLayout.readingWidth)
        .frame(maxWidth: .infinity)
    }
}
