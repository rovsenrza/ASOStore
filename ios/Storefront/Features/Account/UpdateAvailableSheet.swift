import SwiftUI

/// Shown once per launch when the server reports a newer storefront build for this device's
/// team (AuthController::resolveAppUpdate) — the app itself has no update mechanism of its own,
/// so this points people back to the site to re-download.
struct UpdateAvailableSheet: View {
    let update: AppUpdateDTO
    @Environment(\.apiClient) private var apiClient
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var portalURL: URL?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ScrollView {
            VStack(spacing: AppSpacing.section) {
                BrandMark(size: 64)
                    .padding(.top, AppSpacing.standard)

                VStack(spacing: AppSpacing.compact) {
                    Text("Доступно обновление")
                        .font(.sectionTitle)
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    Text("Новая версия Ru App Store\(update.version.map { " \($0)" } ?? "") готова на сайте.")
                        .font(.rowSubtitle)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                VStack(spacing: AppSpacing.cozy) {
                    Button("Обновить") {
                        if let portalURL {
                            openURL(portalURL.appending(path: "install.html"))
                        }
                        dismiss()
                    }
                    .buttonStyle(.capsule(.filled, size: .large))
                    .disabled(portalURL == nil)
                    .accessibilityIdentifier("update-sheet-update")

                    Button("Не сейчас") { dismiss() }
                        .buttonStyle(.capsule(.tinted, size: .large))
                }
            }
            .padding(.horizontal, AppSpacing.standard)
            .padding(.bottom, AppSpacing.standard)
        }
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium])
        .task { portalURL = try? apiClient.environment.portalURL }
    }
}

#Preview {
    Color.clear.sheet(isPresented: .constant(true)) {
        UpdateAvailableSheet(update: AppUpdateDTO(version: "1.6", buildNumber: 11))
            .previewEnvironment()
    }
}
