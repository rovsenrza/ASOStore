import SwiftUI

/// Shown above cached content while the network is unavailable.
struct StaleDataBanner: View {
    var body: some View {
        InlineBanner(systemImage: "wifi.slash", title: "Нет сети. Показываем сохранённое.")
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("stale-banner")
    }
}
