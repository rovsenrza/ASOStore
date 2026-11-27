import SwiftUI

/// The app icon from the catalog. It draws its own 0.5 pt `separator` border and continuous
/// corner radius; call sites add no overlay. While a real icon loads the placeholder is a flat
/// `fill` (no flash of wrong art); a listing with no icon gets its coloured symbol tile.
struct AppIconView: View {
    let app: StoreApp
    let size: Double
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Group {
            if let url = app.iconURL {
                CachedImage(url: url, maxPixel: ImagePixels.icon(size, scale: displayScale)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    AppPalette.fill
                }
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(AppRadius.shape(AppRadius.icon(size)))
        .overlay {
            AppRadius.shape(AppRadius.icon(size))
                .strokeBorder(AppPalette.separator, lineWidth: 0.5)
        }
        .accessibilityHidden(true)
    }

    private var placeholder: some View {
        Image(systemName: app.systemImage)
            .font(.system(size: size * 0.38, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(app.artwork.color)
    }
}
