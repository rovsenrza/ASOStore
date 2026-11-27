import SwiftUI

/// An icon picture from a URL (the clone's), or from a file URL (the mock's pictures).
struct PictureIconView: View {
    let url: URL
    let size: Double
    @Environment(\.displayScale) private var displayScale
    @State private var local: UIImage?

    var body: some View {
        Group {
            if url.isFileURL {
                if let local {
                    Image(uiImage: local).resizable().scaledToFill()
                } else {
                    AppPalette.fill
                }
            } else {
                CachedImage(url: url, maxPixel: ImagePixels.icon(size, scale: displayScale)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    AppPalette.fill
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(AppRadius.shape(AppRadius.icon(size)))
        .overlay { AppRadius.shape(AppRadius.icon(size)).strokeBorder(AppPalette.separator, lineWidth: 0.5) }
        .accessibilityHidden(true)
        .task(id: url) {
            guard url.isFileURL else { return }
            local = (try? Data(contentsOf: url)).flatMap(UIImage.init(data:))
        }
    }
}
