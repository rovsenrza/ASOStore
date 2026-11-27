import SwiftUI

/// A clone's icon: its own picture, or the original app's. Same clip and 0.5 pt border as `AppIconView`.
struct CloneIconView: View {
    let clone: AppClone
    let app: StoreApp
    var size = IconSize.small

    var body: some View {
        if let url = clone.iconURL {
            PictureIconView(url: url, size: size)
        } else {
            AppIconView(app: app, size: size)
        }
    }
}
