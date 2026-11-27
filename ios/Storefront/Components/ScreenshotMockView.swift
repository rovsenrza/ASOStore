import SwiftUI

/// An illustrative screenshot for previews and mock mode: flat colour, no gradient.
struct ScreenshotMockView: View {
    let app: StoreApp
    let title: String
    let index: Int

    var body: some View {
        VStack(spacing: AppSpacing.standard) {
            Text(title)
                .font(.sectionTitle)
                .multilineTextAlignment(.center)
                .padding(.horizontal, AppSpacing.standard)

            mockInterface

            Spacer(minLength: 0)
        }
        .padding(.top, AppSpacing.section)
        .padding(.horizontal, AppSpacing.standard)
        .frame(width: 236, height: 460)
        .background(app.artwork.color)
        .foregroundStyle(.white)
        .clipShape(AppRadius.shape(AppRadius.card))
        .overlay { AppRadius.shape(AppRadius.card).strokeBorder(AppPalette.separator, lineWidth: 0.5) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Снимок экрана: \(title)")
    }

    private var mockInterface: some View {
        VStack(alignment: .leading, spacing: AppSpacing.cozy) {
            HStack {
                Circle().frame(width: 28, height: 28)
                AppRadius.shape(AppRadius.small).frame(width: 88, height: 10)
                Spacer()
                Circle().frame(width: 24, height: 24)
            }

            ForEach(0..<(index + 2), id: \.self) { row in
                AppRadius.shape(AppRadius.control)
                    .fill(.white.opacity(row == 0 ? 0.3 : 0.17))
                    .frame(height: row == 0 ? 92 : 54)
            }
        }
        .padding(AppSpacing.standard)
        .background(.black.opacity(0.14))
        .clipShape(AppRadius.shape(AppRadius.control))
    }
}
