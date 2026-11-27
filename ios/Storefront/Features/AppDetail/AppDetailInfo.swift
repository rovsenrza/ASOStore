import SwiftUI

/// «Информация»: seller, category, size, compatibility, age, last update, installs, version
/// and the listing's links, as one card.
struct AppDetailInfo: View {
    let app: StoreApp
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let rows = AppInfoRow.rows(for: app)
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: AppSpacing.cozy) {
                SectionHeader("Информация")
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 {
                            Divider()
                        }
                        if let url = row.url {
                            link(row, url: url)
                        } else {
                            fact(row)
                        }
                    }
                }
                .padding(.horizontal, AppSpacing.standard)
                .background(AppPalette.surface, in: AppRadius.shape(AppRadius.card))
            }
        }
    }

    private func fact(_ row: AppInfoRow) -> some View {
        // Side by side normally; stacked at accessibility sizes, where two columns leave
        // a few characters per line.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 16))
        return layout {
            Text(row.title)
                .foregroundStyle(.secondary)
            if !typeSize.isAccessibilitySize {
                Spacer(minLength: 0)
            }
            Text(row.value)
                .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
        }
        .font(.rowSubtitle)
        .padding(.vertical, AppSpacing.compact)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func link(_ row: AppInfoRow, url: URL) -> some View {
        Link(destination: url) {
            HStack(spacing: 12) {
                Text(row.title)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: row.symbol)
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .font(.rowSubtitle)
            .padding(.vertical, AppSpacing.compact)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .accessibilityHint(url.scheme == "mailto" ? "Написать письмо" : "Откроется в браузере")
    }
}
