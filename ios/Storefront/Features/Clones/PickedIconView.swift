import SwiftUI

/// A picture the customer picked, shown as an icon.
struct PickedIconView: View {
    let image: UIImage
    let size: Double

    var body: some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(AppRadius.shape(AppRadius.icon(size)))
            .overlay { AppRadius.shape(AppRadius.icon(size)).strokeBorder(AppPalette.separator, lineWidth: 0.5) }
            .accessibilityHidden(true)
    }
}
