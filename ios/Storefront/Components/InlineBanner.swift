import SwiftUI

/// A notice above content (redesign spec §3.8): `surface` background, radius 12, padding 12, no
/// border. The glyph is `.secondary` (neutral), `warning` or `negative`. The action (a compact
/// capsule) sits to the right when it fits, under the text otherwise.
struct InlineBanner<Action: View>: View {
    enum Tone { case neutral, warning, critical }

    let tone: Tone
    let systemImage: String
    let title: String
    var message: String?
    var onDismiss: (() -> Void)?
    let action: Action

    init(
        tone: Tone = .neutral,
        systemImage: String,
        title: String,
        message: String? = nil,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder action: () -> Action
    ) {
        self.tone = tone
        self.systemImage = systemImage
        self.title = title
        self.message = message
        self.onDismiss = onDismiss
        self.action = action()
    }

    var body: some View {
        HStack(alignment: .top, spacing: AppSpacing.cozy) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(glyphStyle)
                .accessibilityHidden(true)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: AppSpacing.cozy) {
                    text
                    action
                }
                VStack(alignment: .leading, spacing: AppSpacing.compact) {
                    text
                    action
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Скрыть до завтра")
                // The 44 pt target extends past the 12 pt padding instead of growing the banner.
                .padding(-AppSpacing.cozy)
            }
        }
        .padding(AppSpacing.cozy)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.surface, in: AppRadius.shape(AppRadius.control))
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: AppSpacing.tight) {
            Text(title)
                .font(.rowSubtitle.weight(.semibold))
                .foregroundStyle(.primary)
            if let message {
                Text(message)
                    .font(.meta)
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var glyphStyle: Color {
        switch tone {
        case .neutral: .secondary
        case .warning: AppPalette.warning
        case .critical: AppPalette.negative
        }
    }
}

extension InlineBanner where Action == EmptyView {
    init(tone: Tone = .neutral, systemImage: String, title: String, message: String? = nil, onDismiss: (() -> Void)? = nil) {
        self.init(tone: tone, systemImage: systemImage, title: title, message: message, onDismiss: onDismiss) { EmptyView() }
    }
}
