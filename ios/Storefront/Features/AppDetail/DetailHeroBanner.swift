import SwiftUI

/// The App Store's product-page artwork: edge to edge from the very top of the screen, under the
/// status bar, fading into the page; pulling down stretches it. Nothing when the listing has no art.
struct DetailHeroBanner: View {
    let url: URL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let height = 300.0

    var body: some View {
        GeometryReader { proxy in
            let pull = reduceMotion ? 0 : max(0, proxy.frame(in: .global).minY)
            ScreenshotImage(url: url)
                .frame(width: proxy.size.width, height: Self.height + pull, alignment: .top)
                .clipped()
                .overlay(alignment: .bottom) {
                    LinearGradient(colors: [.clear, AppPalette.canvas], startPoint: .top, endPoint: .bottom)
                        .frame(height: 120)
                }
                .offset(y: -pull)
        }
        .frame(height: Self.height)
        .accessibilityHidden(true)
    }
}
