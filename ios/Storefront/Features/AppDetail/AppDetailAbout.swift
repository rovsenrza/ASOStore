import SwiftUI

/// «Об этом приложении»: the description, folded when long. Many listings have none yet:
/// they get one quiet line instead of a hole in the page.
struct AppDetailAbout: View {
    let description: String

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.cozy) {
            SectionHeader("Об этом приложении")
            if description.isEmpty {
                Label("Описание скоро появится", systemImage: "text.alignleft")
                    .font(.rowSubtitle)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("detail-description-placeholder")
            } else {
                ExpandableText(text: description)
            }
        }
    }
}
