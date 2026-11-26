import SwiftUI

/// A section title (redesign spec §3.5): `sectionTitle`, wraps, a heading for VoiceOver, an
/// optional count after it, and an optional «Все» on the right that pushes `value`. Side padding
/// is the caller's.
struct SectionHeader<Destination: Hashable>: View {
    let title: String
    var count: Int?
    private var destination: Destination?

    init(_ title: String, count: Int? = nil) where Destination == Never {
        self.title = title
        self.count = count
        destination = nil
    }

    /// «Все» pushes `value`.
    init(_ title: String, count: Int? = nil, seeAll value: Destination) {
        self.title = title
        self.count = count
        destination = value
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: AppSpacing.compact) {
            titleAndCount
                .frame(maxWidth: .infinity, alignment: .leading)

            if let destination {
                NavigationLink(value: destination) {
                    Text("Все")
                        .font(.buttonCompact)
                        .foregroundStyle(AppPalette.accent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(RowPressStyle())
                .accessibilityLabel("Все: \(title)")
            }
        }
    }

    /// The count follows the title in the same size and a regular weight, in `.secondary`.
    private var titleAndCount: some View {
        HStack(alignment: .firstTextBaseline, spacing: AppSpacing.compact) {
            Text(title)
                .layoutPriority(1)
            if let count {
                Text(String(count))
                    .fontWeight(.regular)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.sectionTitle)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}
