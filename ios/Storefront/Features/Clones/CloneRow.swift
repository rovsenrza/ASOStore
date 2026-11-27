import SwiftUI

/// One clone in the clones card: the layout of `AppRowLayout` (spec §3.2) at icon size 44, with the
/// icon and text column as one button that opens the sheet (so VoiceOver reads a button and a touch
/// dims the row) and the install button beside it. From XXXL the button moves under the text.
struct CloneRow: View {
    let clone: AppClone
    let app: StoreApp
    let isBusy: Bool
    let edit: () -> Void
    let install: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var stacked: Bool { dynamicTypeSize.stacksRows }

    private var status: RowStatus? {
        if case .updateAvailable = clone.installState {
            RowStatus(text: "Доступно обновление", tone: .neutral)
        } else {
            RowStatus.live(for: clone.installState)
        }
    }

    var body: some View {
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: AppSpacing.compact))
            : AnyLayout(HStackLayout(spacing: AppSpacing.cozy))
        layout {
            Button(action: edit) {
                HStack(alignment: stacked ? .top : .center, spacing: AppSpacing.cozy) {
                    CloneIconView(clone: clone, app: app, size: IconSize.small)
                    texts
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(RowPressStyle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([clone.name, status?.text].compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint("Изменить клон")

            InstallButton(state: clone.installState, isBusy: isBusy, subject: clone.name, action: install)
                .padding(.leading, stacked ? IconSize.small + AppSpacing.cozy : 0)
        }
        .padding(.vertical, AppSpacing.compact)
        .frame(minHeight: 76)
        .accessibilityElement(children: .contain)
    }

    private var texts: some View {
        VStack(alignment: .leading, spacing: AppSpacing.tight) {
            Text(clone.name)
                .font(.rowTitle)
                .foregroundStyle(.primary)
                .lineLimit(stacked ? nil : 2)
            if let status {
                Text(status.text)
                    .font(.rowSubtitle)
                    .foregroundStyle(status.color)
                    .lineLimit(stacked ? nil : 2)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
