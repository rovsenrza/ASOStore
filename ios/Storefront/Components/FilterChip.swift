import SwiftUI

/// A capsule choice, many of which sit in a row (redesign spec §3.9). Unselected: `fill`
/// background, `.primary` text. Selected: `accentFill` background, `onAccent` text. Visual height
/// 34, 44 pt hit height. Two- or three-way exclusive choices use the system segmented `Picker`.
struct FilterChip: View {
    let title: String
    var systemImage: String?
    let isSelected: Bool
    let action: () -> Void

    @ScaledMetric(relativeTo: .subheadline) private var height = 34.0

    init(title: String, systemImage: String? = nil, isSelected: Bool, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.isSelected = isSelected
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .lineLimit(1)
            }
            .font(.buttonCompact)
            .foregroundStyle(isSelected ? AppPalette.onAccent : Color.primary)
            .padding(.horizontal, 14)
            .frame(minHeight: height)
            .background(isSelected ? AppPalette.accentFill : AppPalette.fill, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(ChipPressStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .animation(Motion.select, value: isSelected)
    }
}

/// The capsule press: scale 0.96, opacity 0.8.
private struct ChipPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(Motion.press, value: configuration.isPressed)
    }
}
