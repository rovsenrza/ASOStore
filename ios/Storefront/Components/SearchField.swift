import SwiftUI

/// The search field (redesign spec §3.10): 44 pt (scaled), `fill` background, radius 12. While
/// focused a text button «Отмена» appears to its right and clears and unfocuses.
struct SearchField: View {
    @Binding var text: String
    let prompt: String
    var isFocused: FocusState<Bool>.Binding

    @ScaledMetric(relativeTo: .body) private var height = 44.0

    var body: some View {
        HStack(spacing: AppSpacing.cozy) {
            HStack(spacing: AppSpacing.compact) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                TextField(prompt, text: $text)
                    .focused(isFocused)
                    .submitLabel(.search)
                    .onSubmit { isFocused.wrappedValue = false }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("search-field")

                if !text.isEmpty {
                    Button {
                        text = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Очистить")
                    // The 44 pt target reaches past the field's padding.
                    .padding(.trailing, -AppSpacing.cozy)
                }
            }
            .padding(.horizontal, AppSpacing.cozy)
            .frame(minHeight: height)
            .background(AppPalette.fill, in: AppRadius.shape(AppRadius.control))

            if isFocused.wrappedValue {
                Button("Отмена") {
                    text = ""
                    isFocused.wrappedValue = false
                }
                .font(.body)
                .foregroundStyle(AppPalette.accent)
                .frame(minHeight: 44)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(Motion.state, value: isFocused.wrappedValue)
    }
}
