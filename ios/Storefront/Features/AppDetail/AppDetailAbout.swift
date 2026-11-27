import SwiftUI

/// The description, folded at three lines with «ещё», and under it the developer, as on the App Store.
struct AppDetailAbout: View {
    let app: StoreApp

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.standard) {
            if app.description.isEmpty {
                Text("Описание скоро появится")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("detail-description-placeholder")
            } else {
                ExpandableText(text: app.description)
            }
            if app.hasKnownDeveloper {
                developerRow
            }
        }
    }

    @ViewBuilder
    private var developerRow: some View {
        let row = HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(app.developer)
                    .font(.subheadline)
                    .foregroundStyle(app.publisherURL == nil ? Color.primary : AppPalette.accent)
                    .lineLimit(1)
                Text("Разработчик")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if app.publisherURL != nil {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        if let url = app.publisherURL {
            Link(destination: url) { row }
        } else {
            row
        }
    }
}
