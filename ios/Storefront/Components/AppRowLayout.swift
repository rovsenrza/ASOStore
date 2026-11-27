import SwiftUI

/// A status line that replaces a row's subtitle: «Подписываем…», «Готово к установке».
struct RowStatus: Equatable {
    enum Tone { case neutral, positive, negative }
    let text: String
    let tone: Tone

    /// The live status the coordinator's state gives an app row (redesign spec §3.2); nil when
    /// the subtitle stays. The status sits in the text column, where there is room, so the
    /// button stays calm.
    static func live(for state: InstallState) -> RowStatus? {
        switch state {
        case .preparing(let progress): RowStatus(text: "\(InstallStage(progress: progress).title)…", tone: .neutral)
        case .readyToInstall: RowStatus(text: "Готово к установке", tone: .positive)
        case .failed: RowStatus(text: "Не удалось подготовить", tone: .negative)
        default: nil
        }
    }

    var color: Color {
        switch tone {
        case .neutral: .secondary
        case .positive: AppPalette.positive
        case .negative: AppPalette.negative
        }
    }
}

/// The scaffold every row in the app uses (redesign spec §3.2):
///
///     |16| [icon 60] |12| Name, rowTitle, ≤2 lines            |12| [ Получить ] |16|
///                         Subtitle, rowSubtitle secondary, ≤2 lines
///                         Meta, meta secondary, ≤2 lines (optional)
///
/// Minimum height 76, text column gap 4, vertical padding 8. At XXXL and the accessibility text
/// sizes the button moves under the text column and line limits are lifted. The side margin is the
/// caller's. Call `opens(_:)` to make the icon and text one link to an app page.
struct AppRowLayout<Icon: View, Trailing: View>: View {
    let title: String
    var subtitle: String?
    var status: RowStatus?
    var meta: String?
    var iconSize: Double
    let icon: Icon
    let trailing: Trailing
    private var route: AppRoute?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(
        title: String,
        subtitle: String? = nil,
        status: RowStatus? = nil,
        meta: String? = nil,
        iconSize: Double = IconSize.row,
        @ViewBuilder icon: () -> Icon,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.status = status
        self.meta = meta
        self.iconSize = iconSize
        self.icon = icon()
        self.trailing = trailing()
    }

    /// The icon and text open the app page; the trailing button stays its own element.
    func opens(_ route: AppRoute) -> Self {
        var copy = self
        copy.route = route
        return copy
    }

    private var stacked: Bool { dynamicTypeSize.stacksRows }

    var body: some View {
        Group {
            if stacked {
                VStack(alignment: .leading, spacing: AppSpacing.compact) {
                    leading
                    trailing
                        .padding(.leading, iconSize + AppSpacing.cozy)
                }
            } else {
                HStack(spacing: AppSpacing.cozy) {
                    leading
                    trailing
                }
            }
        }
        .padding(.vertical, AppSpacing.compact)
        .frame(minHeight: 76)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var leading: some View {
        if let route {
            NavigationLink(value: route) {
                content
            }
            .buttonStyle(RowPressStyle())
        } else {
            content
        }
    }

    private var content: some View {
        HStack(alignment: stacked ? .top : .center, spacing: AppSpacing.cozy) {
            icon
            textColumn
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    /// Three lines at most (name, subtitle or status, meta), one line each, cut with «…»: every row
    /// in a list is the same height. The second line is kept even when empty.
    private var textColumn: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.rowTitle)
                .foregroundStyle(.primary)
                .lineLimit(stacked ? nil : 1)
            if let status {
                Text(status.text)
                    .font(.rowSubtitle)
                    .foregroundStyle(status.color)
                    .lineLimit(stacked ? nil : 1)
            } else {
                Text(subtitle.flatMap { $0.isEmpty ? nil : $0 } ?? " ")
                    .font(.rowSubtitle)
                    .foregroundStyle(.secondary)
                    .lineLimit(stacked ? nil : 1)
            }
            if let meta, !meta.isEmpty {
                Text(meta)
                    .font(.meta)
                    .foregroundStyle(.secondary)
                    .lineLimit(stacked ? nil : 1)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// «name, subtitle or status, meta».
    private var accessibilityText: String {
        [title, status?.text ?? subtitle, meta]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }
}

extension DynamicTypeSize {
    /// From XXXL up the 92 pt button leaves too little width for the text: it moves under it.
    var stacksRows: Bool { self >= .xxxLarge }
}

/// The hairline between rows, inset to the text column. No divider after the last row.
struct RowSeparator: View {
    var iconSize = IconSize.row
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle()
            .fill(AppPalette.separator)
            .frame(height: 1 / displayScale)
            .padding(.leading, iconSize + AppSpacing.cozy)
            .accessibilityHidden(true)
    }
}
