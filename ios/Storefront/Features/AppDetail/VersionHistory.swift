import SwiftUI

/// «История версий»: earlier versions with their dates and notes, folded until asked for.
struct VersionHistory: View {
    let versions: [AppVersion]
    @State private var isExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.detailReveal(reduceMotion: reduceMotion)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: AppSpacing.compact) {
                    Text("История версий")
                        .font(.bodyText.weight(.medium))
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.bold))
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.vertical, AppSpacing.compact)
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .accessibilityValue(isExpanded ? "Развёрнуто" : "Свёрнуто")
            .accessibilityIdentifier("detail-version-history")

            if isExpanded {
                ForEach(versions) { version in
                    Divider()
                    row(version)
                }
            }
        }
        .padding(.horizontal, AppSpacing.standard)
        .background(AppPalette.surface, in: AppRadius.shape(AppRadius.card))
    }

    private func row(_ version: AppVersion) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.tight) {
            // Version and date side by side, or stacked when the text is too large for one line.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    title(version)
                    Spacer(minLength: 12)
                    date(version)
                }
                VStack(alignment: .leading, spacing: 2) {
                    title(version)
                    date(version)
                }
            }
            if version.notes.isEmpty {
                Text("Без описания изменений")
                    .font(.rowSubtitle)
                    .foregroundStyle(.secondary)
            } else {
                Text(version.notes)
                    .font(.rowSubtitle)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, AppSpacing.cozy)
        .accessibilityElement(children: .combine)
    }

    private func title(_ version: AppVersion) -> some View {
        Text("Версия \(version.version)")
            .font(.rowSubtitle.weight(.semibold))
    }

    @ViewBuilder
    private func date(_ version: AppVersion) -> some View {
        if let releasedAt = version.releasedAt {
            Text(AppDetailFormat.fullDate(releasedAt))
                .font(.rowSubtitle)
                .foregroundStyle(.secondary)
        }
    }
}
