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
            // Glass: light falls from the top-left like on the logo's pills.
            AppRadius.shape(AppRadius.icon(size))
                .fill(LinearGradient(colors: [.white.opacity(0.28), .clear, .black.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .allowsHitTesting(false)
        }
        .overlay {
            AppRadius.shape(AppRadius.icon(size))
                .strokeBorder(LinearGradient(colors: [.white.opacity(0.55), AppPalette.separator], startPoint: .top, endPoint: .bottom), lineWidth: 0.75)
        }
        // Lifted off the page.
        .shadow(color: app.artwork.color.opacity(0.28), radius: size * 0.12, y: size * 0.08)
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
