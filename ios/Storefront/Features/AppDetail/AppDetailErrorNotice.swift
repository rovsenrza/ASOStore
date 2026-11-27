import SwiftUI

/// The detail request failed: says so and offers to try again.
struct AppDetailErrorNotice: View {
    let error: APIError
    /// Nothing about the app is known yet (opened from a link), not just its description.
    var appIsUnknown = false
    let retry: () -> Void

    private var isOffline: Bool {
        error.code == .offline || error.code == .networkError
    }

    var body: some View {
        InlineBanner(
            systemImage: isOffline ? "wifi.slash" : "exclamationmark.triangle",
            title: isOffline ? "Нет подключения к интернету" : (appIsUnknown ? "Не удалось загрузить приложение" : "Не удалось загрузить описание")
        ) {
            Button("Повторить", action: retry)
                .buttonStyle(.capsule(.tinted))
        }
        .accessibilityIdentifier("detail-error")
    }
}
